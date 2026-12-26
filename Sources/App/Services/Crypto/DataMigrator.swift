import Foundation

/// Converts a data folder's existing PHI between plaintext and sealed form when
/// encryption is turned on or off — the bulk pass so a folder that already has
/// sessions in it isn't left half-protected.
///
///   enable:  migrate(from: .passthrough, to: <keyed>)   plaintext → sealed
///   disable: migrate(from: <keyed>,      to: .passthrough) sealed → plaintext
///
/// It knows the same layout `Store` writes:
///   Patients/<slug>/patient.json, patient_chat.json
///   Patients/<slug>/ChatThreads/<id>.json
///   Patients/<slug>/<…_Session>/{transcript.txt, summary.txt, chat.json,
///                                 note.<format>.txt, note.<format>.meta.json, note.<format>.signed.json, transcript.raw[.n].txt, digest.json, digest-sections.json, consent.json,
///                                 mic.caf, call.caf}
///   Aletheia.sqlite  (the comment/notes DB, field-level)
///
/// `session.json` (a session's id + date) is deliberately **not** in this list:
/// it's plaintext identity — no name or note text, and its date is already in
/// the cleartext folder name. Keeping it out means the encryption toggle can't
/// leave a session's id unreadable and orphan its annotations. Don't add it.
///
/// Text/JSON go through the one-shot cipher, audio through the streaming one,
/// and the database through `CommentStore.reencrypt`. Errors are collected per
/// item rather than aborting, and a folder that can't be listed is one: a keyed
/// protector reads plaintext and sealed files alike, so a partially-converted
/// folder still works and the pass can be safely re-run.
///
/// Turning encryption off ends in removing the only key, so `EncryptionManager`
/// surrounds that pass with two checks: `unreadableItems` before anything is
/// converted, and `scanForSealedItems` before the key goes. `sealPlaintext`
/// puts back what a pass that failed or was cut short had converted.
enum DataMigrator {
    /// The `.caf` recordings, migrated with the streaming cipher.
    private static let audioNames = ["mic.caf", "call.caf"]
    /// The fixed one-shot-sealed text/JSON files in a session folder. The
    /// per-format notes (`note.<format>.txt`) are added by `sessionFiles(in:)`.
    private static let sessionFileNames = ["transcript.txt", "summary.txt", "chat.json", Store.digestFileName, Store.digestSectionsFileName, Store.consentFileName]
    /// The one-shot-sealed files directly under a patient folder.
    private static let patientFileNames = ["patient.json", "patient_chat.json"]

    struct Result {
        var converted = 0
        /// What couldn't be converted, as paths inside the data folder.
        var failures: [String] = []
        /// The app was quitting, so the pass stopped at the next file.
        var wasStopped = false
        var isComplete: Bool { failures.isEmpty && !wasStopped }
    }

    /// Why the snapshot taken before a conversion was taken, as its file name has it.
    private static let preImageReason = "pre-encryption-change"

    @discardableResult
    static func migrate(
        root: URL, from: FileProtector, to: FileProtector, monitor: ConversionMonitor? = nil
    ) -> Result {
        let fm = FileManager.default
        var result = Result()

        // What a crash left half written is readable too, so it is sealed with the rest.
        let found = items(root: root, includingUnfinishedWrites: to.requiresProtection, failures: &result.failures)
        var tally = Tally(found, monitor: monitor)
        for item in found {
            if monitor?.isStopped == true {
                result.wasStopped = true
                return result
            }
            defer { tally.finished(item) }
            do {
                try convert(item, from: from, to: to)
                result.converted += 1
            } catch {
                result.failures.append(label(item.url, in: root))
            }
        }

        // Database (field-level): decode with `from`, encode with `to`. Snapshot
        // first — a bulk PHI rewrite is exactly the kind of operation worth being
        // able to roll back if it's interrupted or fails partway.
        let dbURL = CommentStore.databaseURL(root: root)
        if fm.fileExists(atPath: dbURL.path) {
            if let store = CommentStore(root: root, protector: from) {
                let preImage = DatabaseSnapshotManager(root: root).makeSnapshot(of: store, reason: preImageReason)
                if store.reencrypt(to: to) {
                    result.converted += 1
                    // A pre-image is sealed under `from`, so when *enabling*
                    // encryption it holds every record in plaintext. Now that the
                    // live database is sealed (and readable — the re-seal is
                    // per-record and a keyed protector reads both forms) that copy
                    // is pure exposure: it would sit beside the keystore for good.
                    // Keep it on failure (below), where it is the way back.
                    if let preImage, !from.isEncrypting, to.isEncrypting {
                        try? fm.removeItem(at: preImage)
                    }
                    if !from.isEncrypting, to.isEncrypting { removeOlderPlaintextDatabaseCopies(root: root) }
                } else {
                    result.failures.append("Aletheia.sqlite")
                }
            } else {
                result.failures.append("Aletheia.sqlite")
            }
        }

        return result
    }

    /// Deletes the rolling snapshots and schema-migration pre-images. Each is a
    /// full copy of the database made before encryption was on, so the field
    /// values in it are plaintext and it would sit beside the keystore for good.
    /// Only the `.sqlite` copies go; the JSON bundles are resealed above.
    private static func removeOlderPlaintextDatabaseCopies(root: URL) {
        for url in databaseCopies(root: root) { try? FileManager.default.removeItem(at: url) }
    }

    private static func databaseCopies(root: URL) -> [URL] {
        let fm = FileManager.default
        BackupLayout.adoptLegacy(dataRoot: root, fileManager: fm)
        return [BackupLayout.Kind.snapshots, .migrations].flatMap { kind -> [URL] in
            let dir = BackupLayout.directory(kind, dataRoot: root)
            let entries = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            return entries.filter { $0.pathExtension == "sqlite" }
        }
    }

    /// The copies that turning encryption on would have removed, had it not been cut
    /// short: those with a readable record in them, and a pre-image it was still
    /// writing. Copies made while encryption was on are sealed and aren't among them.
    static func readableDatabaseCopies(root: URL) -> [URL] {
        databaseCopies(root: root).filter { url -> Bool in
            do {
                return try SQLitePersistenceCore.anyPayload(inCopyAt: url) { !RecordPayloadCodec.isSealed($0) }
            } catch {
                return (error as? DatabaseOpenFailure)?.kind == .corrupt
                    && url.lastPathComponent.hasSuffix("-\(preImageReason).sqlite")
            }
        }
    }

    /// Whether `url` is a session folder whose files must be converted. Mirrors
    /// how `Store` recognises sessions: a folder carrying `session.json`, or one
    /// named `…_Session`. It must also accept `…_Session-2`, `…_Session-3` — the
    /// names `Store.createSession` gives a second and later session on the same
    /// day. Matching only the `_Session` *suffix* skipped those folders, so
    /// turning encryption off removed the keystore while their transcript,
    /// summary and audio were still sealed: permanent, silent data loss.
    static func isSessionFolder(_ url: URL) -> Bool {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return false }
        if url.lastPathComponent.contains("_Session") { return true }
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("session.json").path)
    }

    /// The fixed session files plus whichever `note.<format>.txt` files (and their
    /// `.meta.json` fingerprint sidecars and `.generated` / `.previous`
    /// companions) are in `sessionDir`. Enumerated rather than generated from the
    /// format list so a note for a format that no longer exists is still
    /// converted, not stranded.
    static func sessionFiles(in sessionDir: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: sessionDir.path)) ?? []
        return sessionFileNames + names.filter {
            Store.isNoteFileName($0) || Store.isNoteMetaFileName($0) || Store.isNoteSidecarFileName($0)
                || Store.isNoteSignatureFileName($0) || NoteLifecycle.isRawTranscriptName($0)
        }.sorted()
    }

    // MARK: - Checks around removing the key

    /// The items that don't open with `protector`, as paths inside the data
    /// folder. Reads everything the pass converts and changes nothing.
    /// Cut short, with what it had found, when `monitor` says the app is quitting.
    static func unreadableItems(
        root: URL, using protector: FileProtector, monitor: ConversionMonitor? = nil
    ) -> [String] {
        var failures: [String] = []
        let found = items(root: root, failures: &failures)
        var tally = Tally(found, monitor: monitor)
        for item in found {
            if monitor?.isStopped == true { return failures }
            defer { tally.finished(item) }
            do {
                if item.isAudio {
                    try protector.verifyLargeFile(at: item.url)
                } else {
                    _ = try protector.data(contentsOf: item.url)
                }
            } catch {
                failures.append(label(item.url, in: root))
            }
        }
        let dbURL = CommentStore.databaseURL(root: root)
        if FileManager.default.fileExists(atPath: dbURL.path) {
            let opens = CommentStore(root: root, protector: protector)?.everyRecordOpens ?? false
            if !opens { failures.append(dbURL.lastPathComponent) }
        }
        return failures
    }

    /// Whether `sealPlaintext` has anything to do: something it converts is still
    /// readable, or couldn't be looked at. Reads only how each file starts.
    static func holdsPlaintext(root: URL) -> Bool {
        var failures: [String] = []
        let found = items(root: root, includingUnfinishedWrites: true, failures: &failures)
        guard failures.isEmpty, found.allSatisfy({ (try? isSealed($0.url)) == true }) else { return true }
        let dbURL = CommentStore.databaseURL(root: root)
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return false }
        guard let records = try? SQLitePersistenceCore(url: dbURL)?.readEveryRecord() else { return true }
        return records.contains { !RecordPayloadCodec.isSealed($0.payload) }
    }

    /// Seals every item that is still plaintext and leaves sealed ones alone.
    /// For a folder that is encrypted but was left partly readable by a pass
    /// that failed or was cut short. Seals nothing with a key that isn't the
    /// folder's, which would split its files between two keys.
    static func sealPlaintext(
        root: URL, using protector: FileProtector, monitor: ConversionMonitor? = nil
    ) -> Result {
        var result = Result()
        let found = items(root: root, includingUnfinishedWrites: true, failures: &result.failures)
        guard fits(protector, found) else {
            result.failures.append(Keystore.fileName)
            return result
        }
        var tally = Tally(found, monitor: monitor)
        for item in found {
            if monitor?.isStopped == true {
                result.wasStopped = true
                return result
            }
            defer { tally.finished(item) }
            do {
                guard try !isSealed(item.url) else { continue }
                try convert(item, from: .passthrough, to: protector)
                result.converted += 1
            } catch {
                result.failures.append(label(item.url, in: root))
            }
        }
        let dbURL = CommentStore.databaseURL(root: root)
        if FileManager.default.fileExists(atPath: dbURL.path) {
            let store = CommentStore(root: root, protector: protector)
            if store?.sealPlaintextRecords() != true {
                result.failures.append(dbURL.lastPathComponent)
            } else if store?.everyRecordOpens == true {
                // Not before: a readable copy may be the only one of a damaged record.
                for copy in readableDatabaseCopies(root: root) {
                    do { try FileManager.default.removeItem(at: copy) } catch {
                        result.failures.append(label(copy, in: root))
                    }
                }
            }
        }
        return result
    }

    /// Whether `protector` holds the key `items` are sealed with, judged by the
    /// first few sealed text files: one that opens is enough, since the others may
    /// be damaged. A folder with none sealed has no key to disagree with.
    private static func fits(_ protector: FileProtector, _ items: [Item]) -> Bool {
        var refused = 0
        for item in items where !item.isAudio && refused < 5 {
            guard (try? isSealed(item.url)) == true else { continue }
            if (try? protector.data(contentsOf: item.url)) != nil { return true }
            refused += 1
        }
        return refused == 0
    }

    /// What a look through the whole data folder found.
    struct SealedScan {
        /// Files, and the database, that hold something sealed.
        var sealed: [String] = []
        /// Aletheia's own folders, and files, that couldn't be read, so may hold
        /// something sealed.
        var unchecked: [String] = []
        /// Folders that aren't Aletheia's and couldn't be listed (the system's own
        /// hidden ones, say, when the data folder is the top of a disk).
        var uncheckedElsewhere: [String] = []
    }

    /// Looks through every file under `root`, not only the ones the pass knows,
    /// for anything sealed. Leaves out encrypted backup archives, which are
    /// sealed on purpose, and the hidden files an interrupted write leaves
    /// beside the original it never replaced.
    static func scanForSealedItems(root: URL) -> SealedScan {
        let fm = FileManager.default
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        var scan = SealedScan()
        guard fm.fileExists(atPath: base.path) else {
            scan.unchecked.append(base.lastPathComponent)
            return scan
        }
        var unlisted: [URL] = []
        guard let walker = fm.enumerator(
            at: base, includingPropertiesForKeys: [.isRegularFileKey], options: [],
            errorHandler: { url, _ in
                unlisted.append(url)
                return true
            }
        ) else {
            scan.unchecked.append(base.lastPathComponent)
            return scan
        }
        for case let url as URL in walker {
            if url.pathExtension == EncryptedBackupArchive.fileExtension || isUnfinishedWrite(url.lastPathComponent) { continue }
            do {
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
                if try isSealed(url) { scan.sealed.append(label(url, in: base)) }
            } catch where fm.fileExists(atPath: url.path) {
                scan.unchecked.append(label(url, in: base))
            } catch {
                continue // gone since it was listed, like the database's own journal
            }
        }
        let own: Set<String> = [
            "Patients", BackupLayout.rootName,
            BackupLayout.legacyMigrationsFolderName, BackupLayout.legacySnapshotsFolderName,
        ]
        for folder in unlisted {
            // The data folder itself has no path inside it, and counts as Aletheia's.
            let top = path(of: folder, in: base)?.split(separator: "/").first.map(String.init)
            if let top, !own.contains(top) {
                scan.uncheckedElsewhere.append(label(folder, in: base))
            } else {
                scan.unchecked.append(label(folder, in: base))
            }
        }

        let dbURL = CommentStore.databaseURL(root: base)
        if fm.fileExists(atPath: dbURL.path) {
            if let records = try? SQLitePersistenceCore(url: dbURL)?.readEveryRecord() {
                if records.contains(where: { RecordPayloadCodec.isSealed($0.payload) }) {
                    scan.sealed.append(dbURL.lastPathComponent)
                }
            } else {
                scan.unchecked.append(dbURL.lastPathComponent)
            }
        }
        return scan
    }

    // MARK: - Items

    /// A file to convert.
    private struct Item {
        let url: URL
        var isAudio = false
        /// Its size when it was listed, plus something for opening it at all.
        var weight = 0.0

        /// The same item with its weight, or nil when there is no such file.
        var ifPresent: Item? {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            var item = self
            let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            item.weight = Double(size ?? 0) + 4096
            return item
        }
    }

    /// Every patient, chat-thread and session file under the data folder, and
    /// under the pre-migration JSON bundles (`.backups/migrations/files/<snapshot>/`),
    /// which mirror its layout and hold copies of patient.json: a copy taken while
    /// encryption was off would otherwise stay plaintext after it is turned on, and
    /// a sealed one would be unreadable once it is turned off and the key removed.
    ///
    /// A folder that can't be listed is added to `failures`: what it holds would
    /// otherwise be passed over in silence.
    private static func items(
        root: URL, includingUnfinishedWrites: Bool = false, failures: inout [String]
    ) -> [Item] {
        let bundlesDir = BackupLayout.directory(.migrations, dataRoot: root)
            .appendingPathComponent(MigrationBackup.filesFolderName, isDirectory: true)
        _ = list(bundlesDir, in: root, failures: &failures)

        var found: [Item] = []
        for base in [root] + MigrationBackup.fileBundles(inDataRoot: root) {
            let patientsDir = base.appendingPathComponent("Patients", isDirectory: true)
            for patientDir in list(patientsDir, in: root, failures: &failures) where isDirectory(patientDir) {
                found += patientFileNames.map { Item(url: patientDir.appendingPathComponent($0)) }

                // Chat threads live one-per-file under ChatThreads/ with dynamic
                // (UUID) names, so enumerate rather than use a fixed list.
                let threadsDir = patientDir.appendingPathComponent("ChatThreads", isDirectory: true)
                let threads = list(threadsDir, in: root, failures: &failures)
                found += threads.filter { $0.pathExtension == "json" }.map { Item(url: $0) }

                let entries = list(patientDir, in: root, failures: &failures)
                var unfinished = (entries + threads).filter { isUnfinishedWrite($0.lastPathComponent) }
                for sessionDir in entries where isSessionFolder(sessionDir) {
                    unfinished += list(sessionDir, in: root, failures: &failures)
                        .filter { isUnfinishedWrite($0.lastPathComponent) }
                    found += sessionFiles(in: sessionDir).map { Item(url: sessionDir.appendingPathComponent($0)) }
                    found += audioNames.map { Item(url: sessionDir.appendingPathComponent($0), isAudio: true) }
                }
                if includingUnfinishedWrites { found += unfinished.map { Item(url: $0, isAudio: true) } }
            }
        }
        return found.compactMap(\.ifPresent)
    }

    /// How far a pass over `items` has come, by size: one long recording takes
    /// longer than a year of notes. The database comes last and isn't counted.
    private struct Tally {
        private let monitor: ConversionMonitor?
        private let total: Double
        private var done = 0.0

        init(_ items: [Item], monitor: ConversionMonitor?) {
            self.monitor = monitor
            total = monitor == nil ? 0 : items.reduce(0) { $0 + $1.weight }
        }

        mutating func finished(_ item: Item) {
            guard let monitor, total > 0 else { return }
            done += item.weight
            monitor.report(min(1, done / total))
        }
    }

    /// The contents of `dir`: empty when there is no such folder, and noted in
    /// `failures` when there is one that can't be read.
    private static func list(_ dir: URL, in root: URL, failures: inout [String]) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return [] }
        do {
            return try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])
        } catch {
            failures.append(label(dir, in: root))
            return []
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    /// The temporary names `SecureFS` and `FileProtector` write under before the
    /// file takes its real name.
    private static func isUnfinishedWrite(_ name: String) -> Bool {
        name.hasPrefix(".") && name.hasSuffix(".tmp")
    }

    /// Whether the file starts like a sealed one. Throws when it can't be read,
    /// which is not the same as not sealed.
    private static func isSealed(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: DataCipher.magic.count) ?? Data()
        return head == DataCipher.magic || head == ChunkedCipher.magic
    }

    /// `url` as a path inside `root`, or its name when it isn't under it.
    private static func label(_ url: URL, in root: URL) -> String {
        path(of: url, in: root) ?? url.lastPathComponent
    }

    private static func path(of url: URL, in root: URL) -> String? {
        let base = root.standardizedFileURL.path + "/"
        let full = url.standardizedFileURL.path
        return full.hasPrefix(base) ? String(full.dropFirst(base.count)) : nil
    }

    private static func convert(_ item: Item, from: FileProtector, to: FileProtector) throws {
        if !item.isAudio {
            try to.write(try from.data(contentsOf: item.url), to: item.url)
        } else if to.requiresProtection {
            try to.sealLargeFileInPlace(at: item.url) // plaintext → sealed (no-op if already sealed)
        } else {
            try from.openLargeFileInPlace(at: item.url) // sealed → plaintext
        }
    }
}

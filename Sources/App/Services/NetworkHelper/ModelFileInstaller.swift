import Foundation

/// The file a download is written to, and putting it in place once finished:
/// verified against its pinned digest first, and only then swapped in for any
/// existing file.
enum ModelFileInstaller {
    /// Verifies the finished download at `location` and only then moves it to
    /// `destination`. Any failure (a cancelled task too) deletes it and leaves
    /// an existing good file untouched; an unverified file is never at the
    /// final path.
    static func installVerified(from location: URL, to destination: URL, expectedSHA256: String) throws {
        let fm = FileManager.default
        do {
            try ModelDigest.verify(fileAt: location, expectedSHA256: expectedSHA256)
            // Only an unfinished file is kept out of backups.
            try? BackupExclusion.setExcluded(false, at: location)
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: location)
            } else {
                try fm.moveItem(at: location, to: destination)
            }
        } catch {
            try? fm.removeItem(at: location)
            throw error
        }
        removeLeftovers(for: destination)
    }

    /// The file the network helper streams into, until it is checked. Its name
    /// carries the start of the pinned digest, so what is there is only ever
    /// continued as the same file.
    static func stagingURL(for destination: URL, expectedSHA256: String) -> URL {
        destination.appendingPathExtension(String(expectedSHA256.lowercased().prefix(12)))
            .appendingPathExtension("download")
    }

    /// Makes an empty file at `staging` that only its owner can read and that
    /// stays out of backups, in place of any there.
    static func createStagingFile(at staging: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: staging)
        guard fm.createFile(atPath: staging.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw ModelDownloadError.noDestination
        }
        BackupExclusion.markExcluded(staging)
    }

    /// How much of a file is at `staging`: 0 when there is none.
    static func bytesOnDisk(at staging: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: staging.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Removes whatever unfinished downloads of `destination` left beside it,
    /// except `kept`. Only while no download of that file is running.
    static func removeLeftovers(for destination: URL, except kept: URL? = nil) {
        let fm = FileManager.default
        let folder = destination.deletingLastPathComponent()
        let start = destination.lastPathComponent + "."
        let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix(start) && name != kept?.lastPathComponent {
            let file = folder.appendingPathComponent(name)
            if leftoverExtensions.contains(file.pathExtension) { try? fm.removeItem(at: file) }
        }
    }

    /// "partial" and "resume" are files earlier versions wrote; they are only cleaned up.
    private static let leftoverExtensions: Set<String> = ["download", "partial", "resume"]
}

import CryptoKit
import Foundation

/// Streaming AES-256-GCM for large files — the session audio (`mic.caf` /
/// `call.caf`), which can run to hundreds of megabytes an hour. `DataCipher`
/// seals a blob in one shot, holding the whole thing in memory; this seals a
/// file chunk by chunk so peak memory is one chunk, not the whole recording.
///
///   ┌────────┬─────────┬───────────┬────────────┬─ per chunk ───────────────┐
///   │ "ALTC" │ version │ chunkSize │ chunkCount │ len(4) ‖ GCM combined box  │ …
///   │ 4 B    │ 1 B     │ 4 B (BE)  │ 8 B (BE)   │        (repeats)           │
///   └────────┴─────────┴───────────┴────────────┴────────────────────────────┘
///
/// Each chunk is sealed independently with its own random nonce, and the fixed
/// header plus the chunk's index are fed in as GCM **additional authenticated
/// data**. That binds every chunk to its position and to the declared
/// `chunkCount`, so a reordered, duplicated, dropped, or truncated file fails to
/// open rather than silently decrypting to a shorter/scrambled recording.
enum ChunkedCipher {
    static let magic = Data("ALTC".utf8)
    static let version: UInt8 = 1
    static let defaultChunkSize = 1 << 20 // 1 MiB

    /// Per-chunk GCM overhead: 12-byte nonce + 16-byte tag.
    static let gcmOverhead = 28
    /// Accepted range for the header's `chunkSize`.
    static let chunkSizeRange = 4096...(16 << 20)

    private static var headerCount: Int { magic.count + 1 + 4 + 8 }

    enum ChunkedError: LocalizedError, Equatable {
        case notAnEnvelope
        case unsupportedVersion(UInt8)
        case truncated
        case malformed
        case trailingData
        case sourceChanged

        var errorDescription: String? {
            switch self {
            case .notAnEnvelope: return "This file isn't an Aletheia encrypted recording."
            case let .unsupportedVersion(v): return "This recording uses a newer encryption format (v\(v)). Please update Aletheia."
            case .truncated: return "This encrypted recording is incomplete or damaged."
            case .malformed, .trailingData: return "This encrypted recording is damaged."
            case .sourceChanged: return "The file changed while it was being encrypted."
            }
        }
    }

    /// Whether the file at `url` begins with the chunked magic.
    static func isEnvelope(fileAt url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: magic.count)) ?? Data()
        return head == magic
    }

    /// Seals `src` into `dst`, reading and encrypting one chunk at a time.
    /// Throws `sourceChanged` if `src` grows or shrinks while it's being read,
    /// so the result never declares a chunk count it doesn't hold.
    static func seal(fileAt src: URL, to dst: URL, using key: SymmetricKey, chunkSize: Int = defaultChunkSize) throws {
        let fileSize = ((try FileManager.default.attributesOfItem(atPath: src.path))[.size] as? Int) ?? 0
        let input = try FileHandle(forReadingFrom: src)
        defer { try? input.close() }
        try seal(input, size: fileSize, to: dst, using: key, chunkSize: chunkSize)
    }

    /// Seals exactly `size` bytes read from `input` into `dst`.
    static func seal(_ input: FileHandle, size: Int, to dst: URL, using key: SymmetricKey, chunkSize: Int = defaultChunkSize) throws {
        guard chunkSizeRange.contains(chunkSize) else { throw ChunkedError.malformed }
        let chunkCount = size == 0 ? 0 : (size + chunkSize - 1) / chunkSize

        FileManager.default.createFile(atPath: dst.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let output = try FileHandle(forWritingTo: dst)
        defer { try? output.close() }

        var header = Data()
        header.append(magic)
        header.append(version)
        header.appendBigEndian(UInt32(chunkSize))
        header.appendBigEndian(UInt64(chunkCount))
        try output.write(contentsOf: header)

        for index in 0..<chunkCount {
            let chunk = readFully(input, chunkSize)
            guard chunk.count == min(chunkSize, size - index * chunkSize) else { throw ChunkedError.sourceChanged }
            let aad = header + UInt64(index).bigEndianBytes
            let box = try AES.GCM.seal(chunk, using: key, authenticating: aad)
            guard let combined = box.combined else { throw ChunkedError.truncated }
            var framed = Data()
            framed.appendBigEndian(UInt32(combined.count))
            framed.append(combined)
            try output.write(contentsOf: framed)
        }
        guard readFully(input, 1).isEmpty else { throw ChunkedError.sourceChanged }
        // The caller may delete the original as soon as this returns.
        try output.synchronize()
    }

    /// Opens a file produced by `seal` into `dst`. Throws on a wrong key, a
    /// tampered/reordered/truncated file, an unknown version, or a non-envelope.
    static func open(fileAt src: URL, to dst: URL, using key: SymmetricKey) throws {
        var output: FileHandle?
        defer { try? output?.close() }
        try decrypt(fileAt: src, using: key, begin: {
            // Plaintext output: owner-only regardless of umask.
            FileManager.default.createFile(atPath: dst.path, contents: nil, attributes: [.posixPermissions: 0o600])
            output = try FileHandle(forWritingTo: dst)
        }, chunk: { opened in
            try output?.write(contentsOf: opened)
        })
        try output?.synchronize()
    }

    /// Checks that `src` opens with `key`, writing nothing. Throws as `open` does.
    static func verify(fileAt src: URL, using key: SymmetricKey) throws {
        try decrypt(fileAt: src, using: key, begin: {}, chunk: { _ in })
    }

    /// Checks the header and size of `src`, calls `begin`, then hands each
    /// decrypted chunk to `chunk` in order.
    private static func decrypt(
        fileAt src: URL,
        using key: SymmetricKey,
        begin: () throws -> Void,
        chunk: (Data) throws -> Void
    ) throws {
        let input = try FileHandle(forReadingFrom: src)
        defer { try? input.close() }

        let header = readFully(input, headerCount)
        guard header.count == headerCount, header.prefix(magic.count) == magic else {
            throw header.prefix(magic.count) == magic ? ChunkedError.truncated : ChunkedError.notAnEnvelope
        }
        let version = header[header.startIndex + magic.count]
        guard version == Self.version else { throw ChunkedError.unsupportedVersion(version) }
        let chunkSize = Int(header.readBigEndianUInt32(at: magic.count + 1))
        let chunkCount = header.readBigEndianUInt64(at: magic.count + 1 + 4)
        guard chunkSizeRange.contains(chunkSize) else { throw ChunkedError.malformed }

        // The body must hold exactly `chunkCount` framed chunks, each between
        // the minimum (length prefix + empty box) and the maximum (full chunk).
        let fileSize = UInt64(max(0, ((try FileManager.default.attributesOfItem(atPath: src.path))[.size] as? Int) ?? 0))
        let bodySize = fileSize >= UInt64(headerCount) ? fileSize - UInt64(headerCount) : 0
        let minFrame = UInt64(4 + gcmOverhead)
        let maxFrame = UInt64(4 + chunkSize + gcmOverhead)
        let (minBody, minOverflow) = chunkCount.multipliedReportingOverflow(by: minFrame)
        let (maxBody, maxOverflow) = chunkCount.multipliedReportingOverflow(by: maxFrame)
        guard !minOverflow, minBody <= bodySize else { throw ChunkedError.truncated }
        guard !maxOverflow, bodySize <= maxBody else { throw ChunkedError.trailingData }

        try begin()

        for index in 0..<chunkCount {
            let lenData = readFully(input, 4)
            guard lenData.count == 4 else { throw ChunkedError.truncated }
            let len = Int(lenData.readBigEndianUInt32(at: 0))
            guard len >= gcmOverhead, len <= chunkSize + gcmOverhead else { throw ChunkedError.malformed }
            let combined = readFully(input, len)
            guard combined.count == len else { throw ChunkedError.truncated }
            let box = try AES.GCM.SealedBox(combined: combined)
            try chunk(try AES.GCM.open(box, using: key, authenticating: header + index.bigEndianBytes))
        }
        if !readFully(input, 1).isEmpty { throw ChunkedError.trailingData }
    }

    /// Reads exactly `count` bytes, looping until satisfied or EOF (a single
    /// `read(upToCount:)` may return fewer). Returns fewer than `count` only at
    /// end of file.
    private static func readFully(_ handle: FileHandle, _ count: Int) -> Data {
        var buffer = Data()
        while buffer.count < count {
            guard let next = try? handle.read(upToCount: count - buffer.count), !next.isEmpty else { break }
            buffer.append(next)
        }
        return buffer
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt32) { append(contentsOf: value.bigEndianBytes) }
    mutating func appendBigEndian(_ value: UInt64) { append(contentsOf: value.bigEndianBytes) }

    /// Reads a big-endian UInt32 at `offset` (relative to `startIndex`).
    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        let start = startIndex + offset
        return (0..<4).reduce(UInt32(0)) { acc, i in (acc << 8) | UInt32(self[start + i]) }
    }

    /// Reads a big-endian UInt64 at `offset` (relative to `startIndex`).
    func readBigEndianUInt64(at offset: Int) -> UInt64 {
        let start = startIndex + offset
        return (0..<8).reduce(UInt64(0)) { acc, i in (acc << 8) | UInt64(self[start + i]) }
    }
}

private extension UInt32 {
    var bigEndianBytes: [UInt8] { (0..<4).reversed().map { UInt8((self >> ($0 * 8)) & 0xFF) } }
}

private extension UInt64 {
    var bigEndianBytes: [UInt8] { (0..<8).reversed().map { UInt8((self >> (UInt64($0) * 8)) & 0xFF) } }
}

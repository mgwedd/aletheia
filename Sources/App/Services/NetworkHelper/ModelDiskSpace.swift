import Foundation

/// Whether there is room for a model before its download starts. Sizes are in
/// MB of 10^6 bytes, as Finder and the models' published sizes count them.
enum ModelDiskSpace {
    /// Extra free disk space required beyond the model's own size (512 MB).
    static let headroomMB = 512

    /// Free bytes on the volume holding `url`, or `nil` if the filesystem doesn't report it.
    /// A folder that isn't made yet (before a first download) is read from its nearest parent.
    static func availableBytes(at url: URL) -> Int64? {
        var url = url
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
        }
        // Zero is what a volume that doesn't support this reading reports.
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let available = values.volumeAvailableCapacityForImportantUsage, available > 0 {
            return available
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            return free.int64Value
        }
        return nil
    }

    /// Throws unless the volume holding `directory` has room for the rest of a
    /// model of `sizeMB`, of which `bytesHere` are already there, plus the
    /// headroom. An unknown capacity doesn't stop the download.
    static func verify(sizeMB: Int, bytesHere: Int64 = 0, at directory: URL, availableBytes: (URL) -> Int64?) throws {
        guard sizeMB > 0, let available = availableBytes(directory) else { return }
        // Whole MB only, so what is asked for is never short.
        let neededMB = max(sizeMB - Int(bytesHere / 1_000_000), 0) + headroomMB
        if available < Int64(neededMB) * 1_000_000 {
            throw ModelDownloadError.insufficientDiskSpace(neededMB: neededMB)
        }
    }

    /// Whether the volume holding `directory` has less room left than the
    /// headroom: too little to leave an unfinished download on it.
    static func isNearlyFull(at directory: URL, availableBytes: (URL) -> Int64?) -> Bool {
        guard let available = availableBytes(directory) else { return false }
        return available < Int64(headroomMB) * 1_000_000
    }
}

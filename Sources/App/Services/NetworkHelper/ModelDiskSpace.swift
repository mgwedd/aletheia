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

    /// Throws unless the volume holding `directory` has room for a model of
    /// `sizeMB` plus the headroom. An unknown capacity doesn't stop the download.
    static func verify(sizeMB: Int, at directory: URL, availableBytes: (URL) -> Int64?) throws {
        guard sizeMB > 0, let available = availableBytes(directory) else { return }
        let neededMB = sizeMB + headroomMB
        if available < Int64(neededMB) * 1_000_000 {
            throw ModelDownloadError.insufficientDiskSpace(neededMB: neededMB)
        }
    }
}

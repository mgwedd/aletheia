import Foundation

/// The helper's only way onto the network.
///
/// Every request is a plain GET with no body, sent through an ephemeral
/// session that keeps no cookies, cache or credentials. A request is made only
/// to an https URL on `HelperAllowlist`, and a redirect is followed only when
/// it stays on that list. A download that continues a file adds one header, the
/// byte to start from.
final class HelperFetcher {
    /// The largest response `fetchData` accepts (the appcast is a few KB; the
    /// revocation list is capped at 256 KB by its contract).
    static let maxDataBytes = 256 * 1024

    /// A continued download starts at a whole number of these steps, never past
    /// the last. The byte it starts from is the one thing in a request that the
    /// app decides, so it is kept to a small step number whatever the app hands over.
    static let resumeStep: UInt64 = 16 * 1024 * 1024
    static let maxResumeSteps: UInt64 = 2048   // 32 GiB, more than any pinned file

    private let configuration: URLSessionConfiguration

    /// `configuration` is injectable so tests can register a stub URLProtocol.
    init(configuration: URLSessionConfiguration = HelperFetcher.makeConfiguration()) {
        self.configuration = configuration
    }

    /// Ephemeral, with no cookie jar, URL cache or credential store.
    static func makeConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 12 * 60 * 60
        return config
    }

    // MARK: - Commands

    /// The appcast bytes, checked to be a JSON object.
    func fetchAppcast() async throws -> Data {
        let data = try await fetchData(from: HelperEndpoints.appcast, maxBytes: Self.maxDataBytes)
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { throw HelperError.badFeed }
        return data
    }

    /// The license revocation list's bytes (at most `maxDataBytes`), checked only
    /// for its prefix; the app verifies the signature. Makes no request when no
    /// endpoint is configured. `endpoint` is injectable for tests.
    func fetchRevocations(from endpoint: URL? = HelperEndpoints.revocations) async throws -> Data {
        guard let endpoint else { throw HelperError.notConfigured }
        let data = try await fetchData(from: endpoint, maxBytes: Self.maxDataBytes)
        guard data.starts(with: Data("ALETR1.".utf8)) else { throw HelperError.badRevocationList }
        return data
    }

    /// The release archive's URL, read from the appcast this helper fetched.
    func resolveUpdateArchiveURL() async throws -> URL {
        let data = try await fetchAppcast()
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["downloadURL"] as? String,
              let url = URL(string: raw)
        else { throw HelperError.badFeed }
        guard HelperEndpoints.isUpdateArchive(url) else { throw HelperError.notAllowed(url.host ?? "that address") }
        return url
    }

    /// Streams `asset` into `handle`, from the last whole step at or before the
    /// position `handle` is at. The bytes after that step are written again.
    func download(
        _ asset: HelperAsset,
        into handle: FileHandle,
        progress: @escaping (Int64, Int64) -> Void
    ) async throws {
        let url: URL
        if let fixed = asset.fixedURL {
            url = fixed
        } else {
            url = try await resolveUpdateArchiveURL()
        }
        let position = try handle.offset()
        let start = Self.resumeOffset(from: position)
        if start != position { try handle.seek(toOffset: start) }
        try await stream(from: url, into: handle, progress: progress)
    }

    /// Where a download continues when `position` bytes of the file are here.
    static func resumeOffset(from position: UInt64) -> UInt64 {
        min(position / resumeStep, maxResumeSteps) * resumeStep
    }

    // MARK: - Transfers

    func fetchData(from url: URL, maxBytes: Int) async throws -> Data {
        var buffer = Data()
        try await transfer(from: url, progress: { _, _ in }) { chunk in
            buffer.append(chunk)
            if buffer.count > maxBytes { throw HelperError.tooLarge }
        }
        return buffer
    }

    func stream(
        from url: URL,
        into handle: FileHandle,
        progress: @escaping (Int64, Int64) -> Void
    ) async throws {
        let offset = Int64(clamping: try handle.offset())
        try await transfer(from: url, offset: offset, progress: progress) { chunk in
            try handle.write(contentsOf: chunk)
        }
    }

    private func transfer(
        from url: URL,
        offset: Int64 = 0,
        progress: @escaping (Int64, Int64) -> Void,
        sink: @escaping (Data) throws -> Void
    ) async throws {
        guard HelperAllowlist.allows(url) else { throw HelperError.notAllowed(url.host ?? "that address") }
        let request = Self.request(for: url, from: offset)
        let transfer = Transfer(offset: offset, progress: progress, sink: sink)
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                transfer.start(task, continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// A plain GET for `url`, or for its bytes from `offset` on.
    fileprivate static func request(for url: URL, from offset: Int64) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpBody = nil
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
            // Offsets count the file's own bytes, not a compressed copy's.
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        return request
    }

    /// The whole file's size, when `contentRange` says the answer runs from
    /// `offset` to the end of the file; nil for any other part of it.
    static func totalBytes(inContentRange contentRange: String?, from offset: Int64) -> Int64? {
        let start = "bytes \(offset)-"
        guard let contentRange, contentRange.hasPrefix(start) else { return nil }
        let rest = contentRange.dropFirst(start.count).split(separator: "/")
        guard rest.count == 2, let last = Int64(rest[0]), let total = Int64(rest[1]),
              last >= offset, last < Int64.max, last + 1 == total
        else { return nil }
        return total
    }
}

/// One request's delegate: enforces the redirect and status rules and feeds the
/// body to `sink`. `failure` (the first rule broken) wins over the generic
/// error a cancelled task reports.
private final class Transfer: NSObject, URLSessionDataDelegate {
    /// The byte the request starts from: 0 for the whole file.
    private let offset: Int64
    private let progress: (Int64, Int64) -> Void
    private let sink: (Data) throws -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?
    /// Bytes of the file there so far, counting those before `offset`.
    private var written: Int64
    private var expected: Int64 = 0

    init(offset: Int64, progress: @escaping (Int64, Int64) -> Void, sink: @escaping (Data) throws -> Void) {
        self.offset = offset
        written = offset
        self.progress = progress
        self.sink = sink
    }

    func start(_ task: URLSessionDataTask, _ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
        task.resume()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let target = request.url, HelperAllowlist.allows(target) else {
            failure = HelperError.redirectRejected(request.url?.host ?? "an unknown address")
            completionHandler(nil)
            task.cancel()
            return
        }
        // Follow with a fresh GET, never the redirect's own method or body.
        completionHandler(HelperFetcher.request(for: target, from: offset))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            failure = HelperError.transport("The server's answer wasn't HTTP.")
            completionHandler(.cancel)
            return
        }
        guard let size = fileSize(in: http) else {
            completionHandler(.cancel)
            return
        }
        if let final = http.url, !HelperAllowlist.allows(final) {
            failure = HelperError.redirectRejected(final.host ?? "an unknown address")
            completionHandler(.cancel)
            return
        }
        expected = size
        completionHandler(.allow)
    }

    /// The file's size as `response` gives it (-1 when it doesn't say), or nil
    /// with `failure` set when it isn't the answer to this request: the whole
    /// file, or exactly the part from `offset` to its end.
    private func fileSize(in response: HTTPURLResponse) -> Int64? {
        if offset == 0, response.statusCode == 200 { return response.expectedContentLength }
        if offset > 0 {
            switch response.statusCode {
            case 206:
                let range = response.value(forHTTPHeaderField: "Content-Range")
                if let size = HelperFetcher.totalBytes(inContentRange: range, from: offset) { return size }
                failure = HelperError.cannotResume
                return nil
            case 200, 416:
                // The whole file again, or nothing past `offset`.
                failure = HelperError.cannotResume
                return nil
            default:
                break
            }
        }
        failure = HelperError.badStatus(response.statusCode)
        return nil
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try sink(data)
            written += Int64(data.count)
            progress(written, expected)
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: Error? = failure ?? error.map { HelperError.transport($0.localizedDescription) }
        if let result {
            continuation?.resume(throwing: result)
        } else {
            continuation?.resume()
        }
        continuation = nil
    }
}

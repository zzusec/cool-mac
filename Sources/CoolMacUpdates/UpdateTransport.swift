import Foundation

/// Fetches bytes for the updater.
///
/// Implementations must: carry no credentials, refuse to follow a redirect to a
/// host outside `UpdateSource`'s policy, stop at `byteLimit`, and honour
/// `timeout`. Failures are reported as `UpdateError` where they map onto one of
/// its cases, and never as a truncated-but-successful result.
public protocol UpdateTransport: Sendable {
    func data(from url: URL, byteLimit: Int, timeout: Double) async throws -> (Data, URLResponse)
    /// As `data`, but reports transfer progress. `expected` is negative when the
    /// server did not announce a length. A default implementation forwards to
    /// `data` and reports only the start and the end, so fakes stay simple.
    func download(
        from url: URL,
        byteLimit: Int,
        timeout: Double,
        progress: @escaping @Sendable (Int, Int64) -> Void
    ) async throws -> (Data, URLResponse)
}

extension UpdateTransport {
    public func download(
        from url: URL,
        byteLimit: Int,
        timeout: Double,
        progress: @escaping @Sendable (Int, Int64) -> Void
    ) async throws -> (Data, URLResponse) {
        progress(0, -1)
        let result = try await data(from: url, byteLimit: byteLimit, timeout: timeout)
        progress(result.0.count, Int64(result.0.count))
        return result
    }
}

/// The real transport. An ephemeral, credential-free `URLSession` with a hard
/// byte ceiling, a hard deadline and a redirect policy that only allows https
/// `*.githubusercontent.com` targets.
public struct URLSessionUpdateTransport: UpdateTransport, @unchecked Sendable {
    public static let defaultTimeout: Double = 30

    private let session: URLSession

    public init(configuration: URLSessionConfiguration = URLSessionUpdateTransport.credentialFreeConfiguration) {
        self.session = URLSession(configuration: configuration)
    }

    /// Cookies, credential storage and caches are all off: the updater never
    /// authenticates and never reuses anyone else's session state.
    public static var credentialFreeConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpAdditionalHeaders = [:]
        configuration.timeoutIntervalForRequest = defaultTimeout
        configuration.timeoutIntervalForResource = 600
        return configuration
    }

    public func data(from url: URL, byteLimit: Int, timeout: Double) async throws -> (Data, URLResponse) {
        try await transfer(from: url, byteLimit: byteLimit, timeout: timeout, progress: nil)
    }

    public func download(
        from url: URL,
        byteLimit: Int,
        timeout: Double,
        progress: @escaping @Sendable (Int, Int64) -> Void
    ) async throws -> (Data, URLResponse) {
        try await transfer(from: url, byteLimit: byteLimit, timeout: timeout, progress: progress)
    }

    private func transfer(
        from url: URL,
        byteLimit: Int,
        timeout: Double,
        progress: (@Sendable (Int, Int64) -> Void)?
    ) async throws -> (Data, URLResponse) {
        guard byteLimit > 0 else {
            throw UpdateError.assetTooLarge(limit: byteLimit, reported: 0)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout > 0 ? timeout : Self.defaultTimeout)
        request.httpMethod = "GET"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")

        let guardrail = TransferGuard(byteLimit: byteLimit, progress: progress)
        do {
            let (data, response) = try await fetch(request, guardrail: guardrail, timeout: timeout)
            if let blocked = guardrail.blockedRedirectTarget {
                throw UpdateError.disallowedURLHost(blocked)
            }
            if guardrail.didExceedByteLimit || data.count > byteLimit {
                throw UpdateError.assetTooLarge(limit: byteLimit, reported: data.count)
            }
            let announced = response.expectedContentLength
            if announced > 0 && announced > Int64(byteLimit) {
                throw UpdateError.assetTooLarge(limit: byteLimit, reported: Int(clamping: announced))
            }
            return (data, response)
        } catch let error as UpdateError {
            throw error
        } catch is CancellationError {
            throw UpdateError.downloadCancelled
        } catch let error as URLError {
            switch error.code {
            case .cancelled:
                if guardrail.blockedRedirectTarget != nil {
                    throw UpdateError.disallowedURLHost(guardrail.blockedRedirectTarget ?? url.absoluteString)
                }
                throw UpdateError.downloadCancelled
            case .timedOut:
                throw UpdateError.downloadTimedOut
            default:
                throw UpdateError.downloadFailed("\(error.code.rawValue) \(error.localizedDescription)")
            }
        } catch {
            if Task.isCancelled { throw UpdateError.downloadCancelled }
            throw UpdateError.downloadFailed(String(describing: error))
        }
    }

    /// Runs the request under a hard deadline and streams bytes incrementally so
    /// `byteLimit` is enforced before buffering arbitrary data and `progress`
    /// fires reliably (`URLSession.data(for:delegate:)` never calls `didReceive`).
    private func fetch(_ request: URLRequest, guardrail: TransferGuard, timeout: Double) async throws -> (Data, URLResponse) {
        let session = self.session
        let limit = guardrail.limit
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                let (bytes, response) = try await session.bytes(for: request, delegate: guardrail)
                guardrail.record(response: response)
                let announced = response.expectedContentLength
                if announced > 0 && announced > Int64(limit) {
                    guardrail.markExceeded()
                    throw UpdateError.assetTooLarge(limit: limit, reported: Int(clamping: announced))
                }
                var buffer = Data()
                if announced > 0 && announced <= Int64(limit) {
                    buffer.reserveCapacity(Int(announced))
                }
                guardrail.reportProgress(received: 0, expected: announced)
                var chunk = [UInt8]()
                chunk.reserveCapacity(32 * 1024)
                for try await byte in bytes {
                    chunk.append(byte)
                    if buffer.count + chunk.count > limit {
                        guardrail.markExceeded()
                        throw UpdateError.assetTooLarge(limit: limit, reported: buffer.count + chunk.count)
                    }
                    if chunk.count >= 32 * 1024 {
                        buffer.append(contentsOf: chunk)
                        chunk.removeAll(keepingCapacity: true)
                        guardrail.reportProgress(received: buffer.count, expected: announced)
                    }
                }
                if !chunk.isEmpty {
                    buffer.append(contentsOf: chunk)
                    guardrail.reportProgress(received: buffer.count, expected: announced)
                }
                return buffer
            }
            if timeout > 0 {
                let clamped = min(timeout, 3600)
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                    throw UpdateError.downloadTimedOut
                }
            }
            guard let data = try await group.next() else {
                throw UpdateError.downloadFailed("传输未返回数据")
            }
            group.cancelAll()
            guard let response = guardrail.response else {
                throw UpdateError.downloadFailed("传输未返回响应")
            }
            return (data, response)
        }
    }
}

/// HTTP response validation shared by the checker and the downloader.
enum UpdateHTTP {
    static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.downloadFailed("响应不是 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw UpdateError.downloadFailed("HTTP 状态码 \(http.statusCode)")
        }
    }
}

/// Enforces the per-transfer limits from inside the session's delegate callbacks
/// and records why a transfer was stopped, so the caller can raise the precise
/// `UpdateError` instead of a generic cancellation.
final class TransferGuard: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    let limit: Int
    private let progress: (@Sendable (Int, Int64) -> Void)?
    private var receivedBytes = 0
    private var exceeded = false
    private var blockedTarget: String?
    private var storedResponse: URLResponse?

    init(byteLimit: Int, progress: (@Sendable (Int, Int64) -> Void)? = nil) {
        self.limit = byteLimit
        self.progress = progress
        super.init()
    }

    func markExceeded() {
        lock.lock(); exceeded = true; lock.unlock()
    }

    func reportProgress(received: Int, expected: Int64) {
        lock.lock()
        receivedBytes = received
        if received > limit { exceeded = true }
        lock.unlock()
        progress?(received, expected)
    }

    var didExceedByteLimit: Bool {
        lock.lock(); defer { lock.unlock() }
        return exceeded
    }

    var blockedRedirectTarget: String? {
        lock.lock(); defer { lock.unlock() }
        return blockedTarget
    }

    var response: URLResponse? {
        lock.lock(); defer { lock.unlock() }
        return storedResponse
    }

    func record(response: URLResponse) {
        lock.lock(); defer { lock.unlock() }
        storedResponse = response
    }

    /// Redirect policy in one place: https only, and only onto the CDN suffix.
    static func redirectDecision(for request: URLRequest) -> (allowed: Bool, target: String) {
        guard let url = request.url else { return (false, "<无地址>") }
        let target = url.absoluteString
        guard url.scheme?.lowercased() == "https" else { return (false, target) }
        guard let host = url.host, UpdateSource.isAllowedRedirectHost(host) else { return (false, target) }
        return (true, target)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let decision = TransferGuard.redirectDecision(for: request)
        if decision.allowed {
            completionHandler(request)
        } else {
            lock.lock()
            blockedTarget = decision.target
            lock.unlock()
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        receivedBytes += data.count
        if receivedBytes > limit { exceeded = true }
        let over = exceeded
        let received = receivedBytes
        let expected = dataTask.response?.expectedContentLength ?? -1
        lock.unlock()
        progress?(received, expected)
        if over { dataTask.cancel() }
    }
}

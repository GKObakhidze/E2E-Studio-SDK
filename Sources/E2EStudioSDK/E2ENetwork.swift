import Foundation

/// SDK 0.4: the requests of a Debug build that E2E Studio started. Every http(s) request the app sends through URLSession passes
/// through `E2ENetworkProtocol`, which sends it on unchanged with the app's own session settings and keeps a copy for Studio
/// (`GET /network`, capability `network`). It also answers Studio's `mock()` and `blockRequest()` (capability `mock`): from the
/// launch (`E2E_SDK_MOCKS`) and as the test changes them (`POST /network/mocks`). Nothing is installed without Studio's launch token,
/// and `E2E_SDK_NETWORK=off` turns it off for one launch. WKWebView loads in another process and is not seen.
enum E2ENetwork {
    static let kept = 300
    static let pageSize = 50
    /// As the web recorder: request and response text up to 20,000 characters.
    static let textLimit = 20_000
    private static let lock = NSLock()
    private static var calls: [[String: Any]] = []
    private static var seq: Int64 = 0
    private static var active = false
    static var installed: Bool { lock.lock(); defer { lock.unlock() }; return active }
    static var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    /// A fallback mock lets the server take this long before it answers instead, as Studio's NetworkMock.FALLBACK_WAIT_MS.
    static let fallbackWait: TimeInterval = 10

    /// One `mock()` or `blockRequest()`. Studio sends the URL pattern as a regular expression, so it means what it means in web tests.
    struct Mock {
        let url: String, regex: NSRegularExpression, method: String?, status: Int, body: Data, contentType: String, abort: Bool, fallback: Bool
        /// The project mock set the rule comes from, reported with the call it answered.
        let set: String?
        init?(_ value: [String: Any]) {
            guard let url = value["url"] as? String, let pattern = value["regex"] as? String,
                  let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            self.url = url; self.regex = regex
            method = (value["method"] as? String)?.uppercased()
            status = value["status"] as? Int ?? 200
            body = Data((value["body"] as? String ?? "").utf8)
            contentType = value["contentType"] as? String ?? "text/plain"
            abort = value["abort"] as? Bool ?? false
            fallback = value["fallback"] as? Bool ?? false
            set = value["set"] as? String
        }
        func matches(_ method: String, _ url: String) -> Bool {
            (self.method == nil || self.method == method.uppercased()) && regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
        }
    }
    private static var mocks: [Mock] = []
    static func setMocks(_ list: [[String: Any]]) {
        let parsed = list.compactMap(Mock.init)
        lock.lock(); mocks = parsed; lock.unlock()
    }
    /// The newest mock for this request, as in the browser and Android's proxy.
    static func mock(_ method: String, _ url: String) -> Mock? {
        lock.lock(); defer { lock.unlock() }
        return mocks.last { $0.matches(method, url) }
    }
    /// A server that answers these is down, not saying no; 500 stays the server's answer.
    static func serverFailed(_ status: Int) -> Bool { [502, 503, 504].contains(status) }

    /// Runs from the SDK's startup before the app's own code, so the sessions the app makes from then on are covered.
    static func installIfRequested() {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        guard let token = env["E2E_SDK_TOKEN"], token.utf8.count >= 32, env["E2E_SDK_NETWORK"]?.lowercased() != "off" else { return }
        // Mocks set before launchApp() answer the app's first requests too.
        let launchMocks = env["E2E_SDK_MOCKS"].flatMap { Data(base64Encoded: $0) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] }?.compactMap(Mock.init)
        lock.lock(); defer { lock.unlock() }
        if let launchMocks, mocks.isEmpty { mocks = launchMocks }
        guard !active else { return }
        active = true
        URLProtocol.registerClass(E2ENetworkProtocol.self) // URLSession.shared
        // Sessions made from a configuration consult only its protocolClasses, so the two factory methods add this protocol.
        for name in ["defaultSessionConfiguration", "ephemeralSessionConfiguration"] {
            guard let original = class_getClassMethod(URLSessionConfiguration.self, NSSelectorFromString(name)),
                  let replacement = class_getClassMethod(URLSessionConfiguration.self, NSSelectorFromString("e2e_" + name)) else { continue }
            method_exchangeImplementations(original, replacement)
        }
        #endif
    }

    static func observing(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        configuration.protocolClasses = [E2ENetworkProtocol.self] + without(configuration.protocolClasses)
        return configuration
    }
    static func without(_ classes: [AnyClass]?) -> [AnyClass] {
        (classes ?? []).filter { ObjectIdentifier($0) != ObjectIdentifier(E2ENetworkProtocol.self) }
    }

    static func record(_ call: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        seq += 1
        var entry = call
        entry["seq"] = seq
        calls.append(entry)
        if calls.count > kept { calls.removeFirst(calls.count - kept) }
    }

    /// The calls after [after], oldest first. `now` is this phone's clock, which Studio uses to move them onto its own.
    static func page(after: Int64) -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        let newer = calls.filter { ($0["seq"] as? Int64 ?? 0) > after }
        let slice = Array(newer.prefix(pageSize))
        let next = (slice.last?["seq"] as? Int64) ?? min(after, seq)
        return ["now": nowMs, "next": next, "more": newer.count > slice.count, "calls": slice]
    }

    static func isMedia(_ contentType: String?) -> Bool {
        guard let type = contentType?.lowercased() else { return false }
        return ["image/", "video/", "audio/", "font/"].contains { type.hasPrefix($0) }
    }
    static func isText(_ contentType: String) -> Bool {
        let type = contentType.lowercased()
        return type.hasPrefix("text/") || ["json", "xml", "javascript", "x-www-form-urlencoded", "graphql"].contains { type.contains($0) }
    }
    /// Text bodies only, cut to [textLimit]; a body without a content type counts when it is valid UTF-8.
    static func text(_ data: Data?, _ contentType: String?) -> String? {
        guard let data, !data.isEmpty else { return nil }
        let head = data.prefix(textLimit * 4)
        let value: String
        if let contentType {
            guard isText(contentType) else { return nil }
            value = String(decoding: head, as: UTF8.self)
        } else {
            guard let decoded = String(data: head, encoding: .utf8) else { return nil }
            value = decoded
        }
        return value.count > textLimit ? String(value.prefix(textLimit)) : value
    }
}

extension URLSessionConfiguration {
    /// Exchanged with +defaultSessionConfiguration and +ephemeralSessionConfiguration while Studio observes, so calling these
    /// calls the originals.
    @objc dynamic class func e2e_defaultSessionConfiguration() -> URLSessionConfiguration {
        E2ENetwork.observing(e2e_defaultSessionConfiguration())
    }
    @objc dynamic class func e2e_ephemeralSessionConfiguration() -> URLSessionConfiguration {
        E2ENetwork.observing(e2e_ephemeralSessionConfiguration())
    }
}

/// Sends the app's requests on: one inner session per app session, made from that session's configuration without this
/// protocol, so cookies, cache, headers, timeouts and TLS settings stay the app's. A few are kept; a dropped one finishes its
/// tasks first. All callbacks run on one serial queue.
final class E2ENetworkSessions: NSObject, URLSessionDataDelegate {
    static let shared = E2ENetworkSessions()
    private final class Entry { weak var app: URLSession?; let inner: URLSession; init(_ app: URLSession, _ inner: URLSession) { self.app = app; self.inner = inner } }
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var plain: URLSession?
    private var owners: [ObjectIdentifier: E2ENetworkProtocol] = [:]
    lazy var queue: OperationQueue = { let q = OperationQueue(); q.maxConcurrentOperationCount = 1; q.name = "dev.e2estudio.sdk.network"; return q }()

    func session(for task: URLSessionTask?) -> URLSession {
        let app = task.flatMap(Self.appSession)
        lock.lock(); defer { lock.unlock() }
        if let app {
            for gone in entries where gone.app == nil { gone.inner.finishTasksAndInvalidate() }
            entries.removeAll { $0.app == nil }
            if let hit = entries.firstIndex(where: { $0.app === app }) { let entry = entries.remove(at: hit); entries.append(entry); return entry.inner }
        } else if let plain { return plain }
        let configuration = (app?.configuration.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.default
        configuration.protocolClasses = E2ENetwork.without(configuration.protocolClasses)
        let inner = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        if let app {
            entries.append(Entry(app, inner))
            if entries.count > 8 { entries.removeFirst().inner.finishTasksAndInvalidate() }
        } else { plain = inner }
        return inner
    }
    /// Private and Debug-only, and checked first: without it the request still goes out, with the default session settings.
    private static func appSession(_ task: URLSessionTask) -> URLSession? {
        guard task.responds(to: NSSelectorFromString("session")) else { return nil }
        return task.value(forKey: "session") as? URLSession
    }
    func track(_ task: URLSessionTask, _ owner: E2ENetworkProtocol) { lock.lock(); owners[ObjectIdentifier(task)] = owner; lock.unlock() }
    private func owner(_ task: URLSessionTask, remove: Bool = false) -> E2ENetworkProtocol? {
        lock.lock(); defer { lock.unlock() }
        return remove ? owners.removeValue(forKey: ObjectIdentifier(task)) : owners[ObjectIdentifier(task)]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        owner(dataTask)?.received(response)
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { owner(dataTask)?.received(data) }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let owner = owner(task) else { completionHandler(request); return }
        completionHandler(nil)
        owner.redirected(response, request)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let owner = owner(task) else { completionHandler(.performDefaultHandling, nil); return }
        owner.challenged(challenge, completionHandler)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        owner(task, remove: true)?.finished(error)
    }
}

/// One app request: sent on through [E2ENetworkSessions], answered to the app as it arrives, recorded when it ends.
final class E2ENetworkProtocol: URLProtocol {
    private static let handled = "dev.e2estudio.sdk.network"
    private var inner: URLSessionDataTask?
    private var method = "GET", url = "", body: String?, authorized = false
    private var started: Int64 = 0, startNanos: UInt64 = 0
    private var response: HTTPURLResponse?
    private var received = Data()
    private var done = false, stopped = false, forwarded = false
    private var mockedBy: String?, mockSet: String?
    private var fallbackMock: E2ENetwork.Mock?

    override class func canInit(with request: URLRequest) -> Bool {
        guard E2ENetwork.installed, let scheme = request.url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return property(forKey: handled, in: request) == nil
    }
    override class func canInit(with task: URLSessionTask) -> Bool {
        // An upload task's body never reaches a URLProtocol, so sending it on would upload nothing: uploads go out directly.
        if task is URLSessionUploadTask || task is URLSessionStreamTask || task is URLSessionWebSocketTask { return false }
        guard let request = task.currentRequest ?? task.originalRequest else { return false }
        return canInit(with: request)
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let copy = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        URLProtocol.setProperty(true, forKey: Self.handled, in: copy)
        // URLSession hands a body over as a stream; it is read once and sent on as data.
        if copy.httpBody == nil, let stream = copy.httpBodyStream { copy.httpBodyStream = nil; copy.httpBody = Self.read(stream) }
        method = copy.httpMethod
        url = copy.url?.absoluteString ?? ""
        started = E2ENetwork.nowMs
        startNanos = DispatchTime.now().uptimeNanoseconds
        body = E2ENetwork.text(copy.httpBody, copy.value(forHTTPHeaderField: "Content-Type"))
        let mock = E2ENetwork.mock(method, url)
        if let mock, !mock.fallback {
            authorized = (copy.allHTTPHeaderFields ?? [:]).keys.contains { $0.caseInsensitiveCompare("Authorization") == .orderedSame }
            serve(mock); return
        }
        fallbackMock = mock
        let session = E2ENetworkSessions.shared.session(for: task)
        let sessionHeaders = (session.configuration.httpAdditionalHeaders ?? [:]).keys.compactMap { $0.base as? String }
        authorized = ((copy.allHTTPHeaderFields ?? [:]).keys + sessionHeaders).contains { $0.caseInsensitiveCompare("Authorization") == .orderedSame }
        let task = session.dataTask(with: copy as URLRequest)
        inner = task
        E2ENetworkSessions.shared.track(task, self)
        task.resume()
        if mock != nil {
            DispatchQueue.global().asyncAfter(deadline: .now() + E2ENetwork.fallbackWait) { [weak self] in
                E2ENetworkSessions.shared.queue.addOperation { self?.fallBack() }
            }
        }
    }

    /// Answers as the mock says: its status, type and body, or a lost connection for `blockRequest()` / `abort = true`.
    private func serve(_ mock: E2ENetwork.Mock) {
        mockedBy = mock.url
        mockSet = mock.set
        guard let address = request.url, !mock.abort,
              let answer = HTTPURLResponse(url: address, statusCode: mock.status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": mock.contentType, "Content-Length": String(mock.body.count)]) else {
            let error = URLError(.networkConnectionLost)
            record(error, failure: "Blocked by the test")
            client?.urlProtocol(self, didFailWithError: error); return
        }
        response = answer
        received = mock.body.prefix(E2ENetwork.textLimit * 4)
        record(nil)
        client?.urlProtocol(self, didReceive: answer, cacheStoragePolicy: .notAllowed)
        if method != "HEAD" { client?.urlProtocol(self, didLoad: mock.body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    /// fallback = true and the server has not answered in time.
    private func fallBack() {
        guard !done, !forwarded, !stopped, let mock = fallbackMock else { return }
        inner?.cancel()
        serve(mock)
    }
    override func stopLoading() { stopped = true; inner?.cancel() }

    private static func read(_ stream: InputStream) -> Data {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
        stream.open(); defer { stream.close() }
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    func received(_ response: URLResponse) {
        guard !done else { return }
        if let mock = fallbackMock, let http = response as? HTTPURLResponse, E2ENetwork.serverFailed(http.statusCode) {
            inner?.cancel(); serve(mock); return
        }
        forwarded = true
        self.response = response as? HTTPURLResponse
        // The inner session already caches in the app's URLCache.
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }
    func received(_ data: Data) {
        guard !done else { return }
        let room = E2ENetwork.textLimit * 4 - received.count
        if room > 0 { received.append(data.prefix(room)) }
        client?.urlProtocol(self, didLoad: data)
    }
    /// The app's session follows the redirect itself (and asks the app's delegate), with a new protocol for the next request;
    /// this one ends as Apple's CustomHTTPProtocol sample ends it.
    func redirected(_ response: HTTPURLResponse, _ request: URLRequest) {
        guard !done, let next = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else { return }
        self.response = response
        record(nil)
        URLProtocol.removeProperty(forKey: Self.handled, in: next)
        client?.urlProtocol(self, wasRedirectedTo: next as URLRequest, redirectResponse: response)
        inner?.cancel()
        client?.urlProtocol(self, didFailWithError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }
    /// Server trust is checked by the system as for any request (an app's own pinning is not asked); other challenges, such as a
    /// client certificate or a password, go to the app. An unanswered one falls back to the system after 30 s.
    func challenged(_ challenge: URLAuthenticationChallenge, _ reply: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let client, challenge.protectionSpace.authenticationMethod != NSURLAuthenticationMethodServerTrust else {
            reply(.performDefaultHandling, nil); return
        }
        let sender = E2EChallengeReply(reply)
        client.urlProtocol(self, didReceive: URLAuthenticationChallenge(authenticationChallenge: challenge, sender: sender))
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { sender.answer(.performDefaultHandling, nil) }
    }

    func finished(_ error: Error?) {
        guard !done else { return }
        if let mock = fallbackMock, error != nil, !forwarded, !stopped { serve(mock); return }
        record(error)
        if stopped { return }
        if let error { client?.urlProtocol(self, didFailWithError: error) } else { client?.urlProtocolDidFinishLoading(self) }
    }
    /// Images, video, audio and fonts are left out, as the web recorder keeps only XHR and fetch.
    private func record(_ error: Error?, failure: String? = nil) {
        done = true
        let type = response?.value(forHTTPHeaderField: "Content-Type")
        if E2ENetwork.isMedia(type) { return }
        var call: [String: Any] = ["method": method, "url": url, "authorized": authorized, "startedAtMs": started,
                                   "durationMs": Int64((DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000)]
        if let status = response?.statusCode { call["status"] = status }
        if let type { call["contentType"] = type }
        if let body { call["body"] = body }
        if let text = E2ENetwork.text(received, type) { call["responseBody"] = text }
        if let error { call["failure"] = failure ?? (stopped ? "Cancelled by the app" : (error as NSError).localizedDescription) }
        if let mockedBy { call["mockedBy"] = mockedBy }
        if let mockSet { call["mockSet"] = mockSet }
        E2ENetwork.record(call)
    }
}

/// The app answers a forwarded challenge here; the first answer goes to the inner session, later ones are ignored.
private final class E2EChallengeReply: NSObject, URLAuthenticationChallengeSender, @unchecked Sendable {
    private let lock = NSLock()
    private var reply: ((URLSession.AuthChallengeDisposition, URLCredential?) -> Void)?
    init(_ reply: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) { self.reply = reply }
    func answer(_ disposition: URLSession.AuthChallengeDisposition, _ credential: URLCredential?) {
        lock.lock(); let pending = reply; reply = nil; lock.unlock()
        pending?(disposition, credential)
    }
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) { answer(.useCredential, credential) }
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) { answer(.useCredential, nil) }
    func cancel(_ challenge: URLAuthenticationChallenge) { answer(.cancelAuthenticationChallenge, nil) }
    func performDefaultHandling(for challenge: URLAuthenticationChallenge) { answer(.performDefaultHandling, nil) }
    func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) { answer(.rejectProtectionSpace, nil) }
}

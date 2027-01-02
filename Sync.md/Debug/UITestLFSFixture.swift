#if DEBUG
import Foundation

/// The `-UITestGitToolsFixture lfs-files` vault's Git LFS server, answered
/// inside the app so the test needs no network: one missing object to
/// download, and a lock held by someone else that only a forced unlock removes.
final class UITestLFSServer: URLProtocol {
    static let endpoint = URL(string: "https://lfs-files.example.invalid/sample")!
    static let lockedPath = "assets/diagram.zip"
    static let object = Data(repeating: 0x5A, count: 3_000_000)
    static var pointer: GitLFSPointer {
        GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: object), size: Int64(object.count))
    }

    private static let chunkCount = 30
    private static let lock = NSLock()
    private static var isLocked = true
    private static var isRunning = false
    private var isStopped = false

    static func start() {
        lock.withLock {
            isLocked = true
            isRunning = true
        }
        URLProtocol.registerClass(UITestLFSServer.self)
    }

    /// Registered classes answer only the shared session; downloads make
    /// their own. Does nothing unless the fixture started the server.
    static func attach(to configuration: URLSessionConfiguration) {
        guard lock.withLock({ isRunning }) else { return }
        configuration.protocolClasses = [UITestLFSServer.self] + (configuration.protocolClasses ?? [])
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == endpoint.host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { Self.lock.withLock { isStopped = true } }

    override func startLoading() {
        guard let url = request.url else { return }
        let held = Self.lock.withLock { Self.isLocked }
        let locks = held
            ? #"[{"id":"1","path":"\#(Self.lockedPath)","locked_at":"2026-12-30T09:00:00Z","owner":{"name":"Alex"}}]"#
            : "[]"
        if url.path.hasSuffix("/objects/batch") {
            respond(200, json: """
            {"objects":[{"oid":"\(Self.pointer.oid)","size":\(Self.pointer.size),
            "actions":{"download":{"href":"https://\(Self.endpoint.host!)/object"}}}]}
            """)
        } else if url.path.hasSuffix("/locks/verify") {
            respond(200, json: #"{"ours":[],"theirs":\#(locks)}"#)
        } else if url.path.hasSuffix("/unlock") {
            let isForced = (body()?["force"] as? Bool) == true
            if isForced { Self.lock.withLock { Self.isLocked = false } }
            respond(isForced ? 200 : 403, json: #"{"lock":{"id":"1","path":"\#(Self.lockedPath)"}}"#)
        } else if url.path.hasSuffix("/locks") {
            respond(200, json: #"{"locks":\#(locks)}"#)
        } else {
            // Slow enough to see the progress and press Cancel.
            respond(200, data: nil)
            DispatchQueue.global().async { [self] in
                let size = Self.object.count / Self.chunkCount
                for chunk in 0..<Self.chunkCount {
                    Thread.sleep(forTimeInterval: 0.15)
                    if Self.lock.withLock({ isStopped }) { return }
                    client?.urlProtocol(self, didLoad: Self.object.subdata(in: (chunk * size)..<((chunk + 1) * size)))
                }
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    private func respond(_ status: Int, json: String) { respond(status, data: Data(json.utf8)) }

    private func respond(_ status: Int, data: Data?) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        guard let data else { return }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> [String: Any]? {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                data.append(buffer, count: count)
            }
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
#endif

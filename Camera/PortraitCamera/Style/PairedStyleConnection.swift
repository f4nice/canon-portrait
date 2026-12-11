import CFNetwork
import Foundation
import Network
import Security

/// One HTTP/1.1 exchange over the TLS connection to the explicitly paired camera server.
final class PairedStyleConnection: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.f4nice.canonportrait.style-connection")
    private let connection: NWConnection
    // Connection callbacks, cancellation and timeout are serialized on queue.
    private var waiter: CheckedContinuation<Data, Error>?
    private var finished = false
    private var timeout: DispatchWorkItem?
    private var connectDeadline: DispatchWorkItem?
    private var ready = false
    private var header = Data()
    private var payload = Data()
    private var bodyLength: Int?
    private let maxBody: Int
    private static let maxHeader = 32 * 1024
    private static let headerEnd = Data([13, 10, 13, 10])

    init(endpoint: URL, peerCertificate: Data, forExport: Bool = false) throws {
        maxBody = (forExport ? 128 : 20) * 1024 * 1024
        guard endpoint.scheme == "https", let host = endpoint.host,
              let number = UInt16(exactly: endpoint.port ?? 443), number > 0,
              let port = NWEndpoint.Port(rawValue: number),
              let pin = SecCertificateCreateWithData(nil, peerCertificate as CFData) else {
            throw StyleServiceError.invalidAddress
        }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, peer, complete in
            let trust = sec_trust_copy_ref(peer).takeRetainedValue()
            let policy = SecPolicyCreateSSL(true, host as CFString)
            guard SecTrustSetPolicies(trust, policy) == errSecSuccess,
                  SecTrustSetAnchorCertificates(trust, [pin] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
                  SecTrustEvaluateWithError(trust, nil),
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let leaf = chain.first,
                  SecCertificateCopyData(leaf) as Data == peerCertificate else {
                complete(false)
                return
            }
            if #available(iOS 18, macOS 15, *) {
                guard let end = SecCertificateCopyNotValidAfterDate(leaf),
                      let start = SecCertificateCopyNotValidBeforeDate(leaf),
                      (start as Date) <= Date(), Date() <= (end as Date) else {
                    complete(false)
                    return
                }
            }
            complete(true)
        }, queue)
        connection = NWConnection(host: .init(host), port: port, using: NWParameters(tls: tls, tcp: .init()))
    }

    func request(url: URL, token: String, body: Data?, contentType: String = "application/json", accept: String = "application/json") async throws -> Data {
        let method = body == nil ? "GET" : "POST"
        let message = CFHTTPMessageCreateRequest(nil, method as CFString, url as CFURL, kCFHTTPVersion1_1).takeRetainedValue()
        guard let host = url.host else { throw StyleServiceError.invalidAddress }
        let authority = url.port.map { "\(host):\($0)" } ?? host
        func field(_ name: String, _ value: String) {
            CFHTTPMessageSetHeaderFieldValue(message, name as CFString, value as CFString)
        }
        field("Host", authority)
        field("Connection", "close")
        field("Accept", accept)
        field("Authorization", "Bearer " + token)
        if let body {
            field("Content-Type", contentType)
            field("Content-Length", String(body.count))
        }
        guard let raw = CFHTTPMessageCopySerializedMessage(message)?.takeRetainedValue() else {
            throw StyleServiceError.invalidResponse
        }
        let wire = raw as Data
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.finished else { continuation.resume(throwing: CancellationError()); return }
                    self.waiter = continuation
                    let timeout = DispatchWorkItem { [weak self] in self?.finish(.failure(URLError(.timedOut))) }
                    self.timeout = timeout
                    self.queue.asyncAfter(deadline: .now() + (body == nil ? 15 : (accept == "image/jpeg" ? 600 : 240)), execute: timeout)
                    // A server the phone has no route to otherwise holds the caller for the system's own TCP
                    // timeout, over a minute, with the page still saying it is working.
                    let deadline = DispatchWorkItem { [weak self] in
                        guard let self, !self.ready else { return }
                        self.finish(.failure(StyleServiceError.unreachable("connect-timeout " + self.pathSummary())))
                    }
                    self.connectDeadline = deadline
                    self.queue.asyncAfter(deadline: .now() + 8, execute: deadline)
                    self.connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            self.ready = true
                            self.connection.send(content: wire, completion: .contentProcessed { error in
                                if let error { self.finish(.failure(error)); return }
                                if let body {
                                    self.connection.send(content: body, completion: .contentProcessed { error in
                                        if let error { self.finish(.failure(error)) } else { self.receive() }
                                    })
                                } else { self.receive() }
                            })
                        case .failed(let error), .waiting(let error):
                            self.finish(.failure(self.ready ? error
                                : StyleServiceError.unreachable(StyleFailure.detail(error) + " " + self.pathSummary())))
                        case .cancelled: self.finish(.failure(CancellationError()))
                        default: break
                        }
                    }
                    self.connection.start(queue: self.queue)
                }
            }
        } onCancel: {
            self.queue.async { self.finish(.failure(CancellationError())) }
        }
    }

    /// Whether the system saw a route, and over which kinds of interface. No addresses or names.
    private func pathSummary() -> String {
        guard let path = connection.currentPath else { return "path=none" }
        let kinds = [(NWInterface.InterfaceType.wifi, "wifi"), (.cellular, "cellular"), (.wiredEthernet, "wired")]
            .filter { path.usesInterfaceType($0.0) }.map(\.1).joined(separator: "+")
        return "path=\(path.status) via=\(kinds.isEmpty ? "none" : kinds)"
    }

    private func receive() {
        guard !finished else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, complete, error in
            guard !self.finished else { return }
            do {
                if let data { try self.consume(data) }
                if let count = self.bodyLength, self.payload.count == count {
                    self.finish(.success(self.payload))
                } else if let error {
                    self.finish(.failure(error))
                } else if complete {
                    self.finish(.failure(StyleServiceError.invalidResponse))
                } else {
                    self.receive()
                }
            } catch { self.finish(.failure(error)) }
        }
    }

    private func consume(_ data: Data) throws {
        if bodyLength == nil {
            header.append(data)
            guard let separator = header.range(of: Self.headerEnd) else {
                if header.count > Self.maxHeader { throw StyleServiceError.tooLarge }
                return
            }
            guard separator.upperBound <= Self.maxHeader else { throw StyleServiceError.tooLarge }
            let message = CFHTTPMessageCreateEmpty(nil, false).takeRetainedValue()
            let parsed = header.withUnsafeBytes { buffer in
                CFHTTPMessageAppendBytes(message, buffer.bindMemory(to: UInt8.self).baseAddress!, separator.upperBound)
            }
            guard parsed, CFHTTPMessageIsHeaderComplete(message) else { throw StyleServiceError.invalidResponse }
            let status = CFHTTPMessageGetResponseStatusCode(message)
            switch status {
            case 200: break
            case 300...399: throw StyleServiceError.redirect
            case 401, 403: throw StyleServiceError.unauthorized
            case 429: throw StyleServiceError.overloaded
            default: throw StyleServiceError.server(status)
            }
            // The paired FastAPI JSON endpoints always supply a length.
            guard CFHTTPMessageCopyHeaderFieldValue(message, "Transfer-Encoding" as CFString) == nil,
                  let raw = CFHTTPMessageCopyHeaderFieldValue(message, "Content-Length" as CFString)?.takeRetainedValue(),
                  let length = Int(raw as String), length >= 0 else { throw StyleServiceError.invalidResponse }
            guard length <= maxBody else { throw StyleServiceError.tooLarge }
            bodyLength = length
            payload.reserveCapacity(length)
            payload.append(contentsOf: header[separator.upperBound...])
            header = Data()
        } else {
            payload.append(data)
        }
        guard let bodyLength, payload.count <= bodyLength else { throw StyleServiceError.invalidResponse }
    }

    private func finish(_ result: Result<Data, Error>) {
        guard !finished else { return }
        finished = true
        timeout?.cancel()
        timeout = nil
        connectDeadline?.cancel()
        connectDeadline = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        waiter?.resume(with: result)
        waiter = nil
    }
}

/// What kind of failure a style request met, for the on-device receipt: a class and a code, nothing else.
enum StyleFailure {
    static func detail(_ error: Error) -> String {
        if case StyleServiceError.unreachable(let how) = error { return "unreachable " + how }
        if let error = error as? NWError {
            switch error {
            case .posix(let code): return "posix:\(code.rawValue)"
            case .dns(let code): return "dns:\(code)"
            case .tls(let status): return "tls:\(status)"
            default: return "network:other"
            }
        }
        if let error = error as? URLError { return "url:\(error.code.rawValue)" }
        if error is CancellationError { return "cancelled" }
        return String(describing: type(of: error))
    }
}

import Foundation
import CryptoKit
import Security

public struct HTTPResponse {
    public var status: Int
    /// Lower-cased header names.
    public var headers: [String: String]
    public var body: Data
    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public enum HTTPBody {
    case none
    case data(Data)
    case file(URL)
}

/// The only network seam: URLSession in the app, an in-memory store in tests.
public protocol HTTPTransport: AnyObject {
    /// With `downloadTo`, a 2xx body is written to that file (the response body is then empty).
    /// `progress` gets bytes sent (uploads) or received (downloads) so far.
    func send(_ request: URLRequest, body: HTTPBody, downloadTo: URL?, progress: ((Int64) -> Void)?) async throws -> HTTPResponse
}

public final class URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    private final class Box {
        var task: URLSessionTask?
        var observation: NSKeyValueObservation?
    }

    public func send(_ request: URLRequest, body: HTTPBody, downloadTo: URL?, progress: ((Int64) -> Void)?) async throws -> HTTPResponse {
        let box = Box()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<HTTPResponse, Error>) in
                func finish(_ data: Data?, _ response: URLResponse?, _ error: Error?) {
                    box.observation = nil
                    if let error { return cont.resume(throwing: error) }
                    guard let http = response as? HTTPURLResponse else { return cont.resume(throwing: URLError(.badServerResponse)) }
                    var headers = [String: String]()
                    for (k, v) in http.allHeaderFields {
                        if let k = k as? String { headers[k.lowercased()] = "\(v)" }
                    }
                    cont.resume(returning: HTTPResponse(status: http.statusCode, headers: headers, body: data ?? Data()))
                }
                let task: URLSessionTask
                if let dest = downloadTo {
                    task = session.downloadTask(with: request) { tmp, response, error in
                        guard let tmp, error == nil else { return finish(nil, response, error) }
                        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                        if (200..<300).contains(status) {
                            do {
                                try? FileManager.default.removeItem(at: dest)
                                try FileManager.default.moveItem(at: tmp, to: dest)
                                finish(Data(), response, nil)
                            } catch {
                                finish(nil, response, error)
                            }
                        } else {
                            finish(try? Data(contentsOf: tmp), response, nil)
                        }
                    }
                    if let progress {
                        box.observation = task.observe(\.countOfBytesReceived) { t, _ in progress(t.countOfBytesReceived) }
                    }
                } else {
                    let done: (Data?, URLResponse?, Error?) -> Void = { finish($0, $1, $2) }
                    switch body {
                    case .none: task = session.dataTask(with: request, completionHandler: done)
                    case .data(let d): task = session.uploadTask(with: request, from: d, completionHandler: done)
                    case .file(let f): task = session.uploadTask(with: request, fromFile: f, completionHandler: done)
                    }
                    if let progress {
                        box.observation = task.observe(\.countOfBytesSent) { t, _ in progress(t.countOfBytesSent) }
                    }
                }
                box.task = task
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }
}

public enum WriteCondition: Equatable {
    case none
    /// `If-None-Match: *`: create only.
    case ifNoneMatchAny
    /// `If-Match: <etag>`: replace only that version (etag sent back exactly as received).
    case ifMatch(String)
}

public struct ObjectInfo: Equatable, Codable {
    public let key: String
    public let size: Int64
    public let lastModified: Date?
    enum CodingKeys: String, CodingKey { case key, size, lastModified = "last_modified" }
}

public struct ListResult: Equatable {
    public var objects: [ObjectInfo] = []
    public var commonPrefixes: [String] = []
}

public protocol SyncStore: AnyObject {
    func get(_ key: String) async throws -> (data: Data, etag: String)?
    func download(_ key: String, to file: URL, progress: ((Int64) -> Void)?) async throws
    @discardableResult func put(_ key: String, data: Data, condition: WriteCondition) async throws -> String
    func putFile(_ key: String, file: URL, condition: WriteCondition, progress: ((Int64) -> Void)?) async throws
    func delete(_ key: String) async throws
    func list(prefix: String, delimiter: String?) async throws -> ListResult
}

private final class PinnedPC: NSObject, URLSessionTaskDelegate {
    let fingerprint: String
    init(_ fingerprint: String) { self.fingerprint = fingerprint }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let certificate = SecTrustGetCertificateAtIndex(trust, 0),
              sha256Hex(SecCertificateCopyData(certificate) as Data) == fingerprint else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

public final class PCStore: SyncStore {
    let endpoint: URL
    let token: String
    let transport: HTTPTransport
    public init(endpoint: URL, token: String, fingerprint: String, transport: HTTPTransport? = nil) throws {
        guard endpoint.scheme == "https", endpoint.host != nil, !token.isEmpty else { throw SyncError.badConfig("Invalid PC pairing details") }
        self.endpoint = endpoint
        self.token = token
        self.transport = transport ?? URLSessionTransport(session: URLSession(configuration: .ephemeral, delegate: PinnedPC(fingerprint), delegateQueue: nil))
    }
    func request(_ method: String, _ key: String?, query: [(String, String)] = [], headers: [(String, String)] = []) -> URLRequest {
        var url = URLComponents(url: endpoint.appendingPathComponent("objects"), resolvingAgainstBaseURL: false)!
        url.queryItems = ([("key", key ?? "")] + query).map { URLQueryItem(name: $0.0, value: $0.1) }
        var req = URLRequest(url: url.url!)
        req.httpMethod = method
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        for (name, value) in headers { req.setValue(value, forHTTPHeaderField: name) }
        return req
    }
    static func conditionHeaders(_ c: WriteCondition) -> [(String, String)] {
        switch c {
        case .none: return []
        case .ifNoneMatchAny: return [("if-none-match", "*")]
        case .ifMatch(let etag): return [("if-match", etag)]
        }
    }

    func send(_ req: URLRequest, body: HTTPBody = .none, downloadTo: URL? = nil, progress: ((Int64) -> Void)? = nil) async throws -> HTTPResponse {
        let r: HTTPResponse
        do {
            r = try await transport.send(req, body: body, downloadTo: downloadTo, progress: progress)
        } catch {
            throw SyncError.wrap(error)
        }
        switch r.status {
        case 200..<300: return r
        case 412, 409: throw SyncError.preconditionFailed(r.status)
        case 404: throw SyncError.notFound
        case 401, 403: throw SyncError.forbidden
        case 500...: throw SyncError.server(r.status)
        default: throw SyncError.http(r.status, String(decoding: r.body.prefix(300), as: UTF8.self))
        }
    }

    /// Object body and ETag, or nil on 404.
    public func get(_ key: String) async throws -> (data: Data, etag: String)? {
        do {
            let r = try await send(request("GET", key))
            return (r.body, r.headers["etag"] ?? "")
        } catch SyncError.notFound {
            return nil
        }
    }

    public func download(_ key: String, to file: URL, progress: ((Int64) -> Void)? = nil) async throws {
        _ = try await send(request("GET", key), downloadTo: file, progress: progress)
    }

    @discardableResult
    public func put(_ key: String, data: Data, condition: WriteCondition = .none) async throws -> String {
        let r = try await send(request("PUT", key, headers: Self.conditionHeaders(condition)), body: .data(data))
        return r.headers["etag"] ?? ""
    }

    public func putFile(_ key: String, file: URL, condition: WriteCondition = .none, progress: ((Int64) -> Void)? = nil) async throws {
        _ = try await send(request("PUT", key, headers: Self.conditionHeaders(condition)), body: .file(file), progress: progress)
    }
    public func delete(_ key: String) async throws {
        do {
            _ = try await send(request("DELETE", key))
        } catch SyncError.notFound {}
    }

    public func list(prefix: String, delimiter: String? = nil) async throws -> ListResult {
        let r = try await send(request("GET", nil, query: [("prefix", prefix), ("delimiter", delimiter ?? "")]))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let parts = try decoder.decode(ListPage.self, from: r.body)
        return ListResult(objects: parts.objects, commonPrefixes: parts.prefixes)
    }
    private struct ListPage: Decodable {
        let objects: [ObjectInfo]
        let prefixes: [String]
        init(from decoder: Decoder) throws {
            var items = try decoder.unkeyedContainer()
            objects = try items.decode([ObjectInfo].self)
            prefixes = try items.decode([String].self)
        }
    }
}

func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

func sha256Hex(_ data: Data) -> String {
    hex(Data(SHA256.hash(data: data)))
}

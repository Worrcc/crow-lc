import Foundation
@testable import CrowSyncCore

/// In-memory PC for sync engine tests.
final class FakePC: HTTPTransport {
    struct Object {
        var data: Data
        var etag: String
        var modified: Date
    }

    var objects = [String: Object]()
    /// Time stamped on writes (LastModified).
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var offline = false
    var forbidden = false
    /// Simulates storage that ignores conditional headers (the probe must refuse it).
    var ignoreConditions = false
    var log = [String]()
    /// Awaited before every object PUT / multipart complete is applied (races).
    var beforeWrite: ((String) async throws -> Void)?
    private var counter = 0

    func send(_ request: URLRequest, body: HTTPBody, downloadTo: URL?, progress: ((Int64) -> Void)?) async throws -> HTTPResponse {
        if offline { throw URLError(.notConnectedToInternet) }
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer secret" else { return HTTPResponse(status: 403) }
        if forbidden { return HTTPResponse(status: 403, body: Data("<Error><Code>AccessDenied</Code></Error>".utf8)) }

        let comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        var query = [String: String]()
        for item in comps.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let key = query["key"] ?? ""
        let method = request.httpMethod ?? "GET"
        log.append("\(method) \(key)")

        let data: Data
        switch body {
        case .none: data = Data()
        case .data(let d): data = d
        case .file(let u): data = try Data(contentsOf: u)
        }
        progress?(Int64(data.count))

        switch method {
        case "GET" where key.isEmpty:
            return list(query)
        case "GET":
            guard let o = objects[key] else { return HTTPResponse(status: 404, body: Data("<Error><Code>NoSuchKey</Code></Error>".utf8)) }
            if let downloadTo {
                try o.data.write(to: downloadTo)
                progress?(Int64(o.data.count))
                return HTTPResponse(status: 200, headers: ["etag": o.etag])
            }
            return HTTPResponse(status: 200, headers: ["etag": o.etag], body: o.data)
        case "PUT":
            try await beforeWrite?(key)
            return write(key, data, request)
        case "DELETE":
            objects[key] = nil
            return HTTPResponse(status: 204)
        default:
            return HTTPResponse(status: 405)
        }
    }

    private func write(_ key: String, _ data: Data, _ request: URLRequest) -> HTTPResponse {
        let existing = objects[key]
        if !ignoreConditions {
            if request.value(forHTTPHeaderField: "If-None-Match") == "*", existing != nil {
                return HTTPResponse(status: 412, body: Data("<Error><Code>PreconditionFailed</Code></Error>".utf8))
            }
            if let want = request.value(forHTTPHeaderField: "If-Match"), existing?.etag != want {
                return HTTPResponse(status: 412, body: Data("<Error><Code>PreconditionFailed</Code></Error>".utf8))
            }
        }
        counter += 1
        let etag = "\"etag-\(counter)\""
        objects[key] = Object(data: data, etag: etag, modified: now)
        return HTTPResponse(status: 200, headers: ["etag": etag])
    }

    private func list(_ q: [String: String]) -> HTTPResponse {
        let prefix = q["prefix"] ?? ""
        let delimiter = q["delimiter"]
        var keys = [String]()
        var prefixes = [String]()
        for k in objects.keys.sorted() where k.hasPrefix(prefix) {
            let rest = k.dropFirst(prefix.count)
            if let d = delimiter, !d.isEmpty, let r = rest.range(of: d) {
                let p = prefix + rest[..<r.upperBound]
                if !prefixes.contains(p) { prefixes.append(p) }
            } else {
                keys.append(k)
            }
        }
        let f = ISO8601DateFormatter()
        let rows: [[String: Any]] = keys.map { key in
            let obj = objects[key]!
            return ["key": key, "size": obj.data.count, "last_modified": f.string(from: obj.modified)]
        }
        return HTTPResponse(status: 200, body: try! JSONSerialization.data(withJSONObject: [rows, prefixes]))
    }
}

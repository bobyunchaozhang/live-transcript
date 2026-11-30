import Foundation
import Network

/// A single bounded JSON endpoint, with no filesystem or media-serving routes.
final class LoopbackBridge: @unchecked Sendable {
    static let port: UInt16 = 17863
    private let listener: NWListener
    private let queue = DispatchQueue(label: "huiting.interview.loopback")
    private let dispatch: @MainActor @Sendable (DeskRequest) throws -> DeskState
    private let host: String

    init(port: UInt16 = LoopbackBridge.port, dispatch: @escaping @MainActor @Sendable (DeskRequest) throws -> DeskState) throws {
        self.dispatch = dispatch
        host = "127.0.0.1:\(port)"
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        listener = try NWListener(using: params)
    }

    func start(onFailure: @escaping @Sendable (String) -> Void) {
        listener.stateUpdateHandler = { if case .failed(let error) = $0 { onFailure(error.localizedDescription) } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 5) { [weak connection] in connection?.cancel() }
            read(connection, bytes: Data())
        }
        listener.start(queue: queue)
    }

    func stop() { listener.cancel() }

    private func read(_ connection: NWConnection, bytes: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [self] data, _, complete, error in
            let bytes = bytes + (data ?? Data())
            guard error == nil, bytes.count <= 24_576 else { connection.cancel(); return }
            guard let end = bytes.range(of: Data("\r\n\r\n".utf8))?.upperBound else {
                if complete || bytes.count > 16_384 { connection.cancel() } else { read(connection, bytes: bytes) }
                return
            }
            let lines = String(decoding: bytes[..<(end - 4)], as: UTF8.self).components(separatedBy: "\r\n")
            let request = lines[0].components(separatedBy: " ")
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { connection.cancel(); return }
                let key = parts[0].lowercased()
                guard headers[key] == nil else { connection.cancel(); return }
                headers[key] = parts[1].trimmingCharacters(in: .whitespaces)
            }
            guard request.count == 3, request[1] == "/v1/desk", request[2] == "HTTP/1.1",
                  headers["host"] == host, headers["origin"] == "null", headers["transfer-encoding"] == nil
            else { respond(connection, 403); return }
            if request[0] == "OPTIONS" {
                let requested = Set((headers["access-control-request-headers"] ?? "").lowercased()
                    .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
                guard headers["access-control-request-method"] == "POST",
                      requested == ["content-type", "x-huiting-desk"] else { respond(connection, 403); return }
                respond(connection, 204, cors: true)
                return
            }
            guard request[0] == "POST", headers["content-type"] == "application/json",
                  headers["x-huiting-desk"] == "1", let count = Int(headers["content-length"] ?? ""),
                  1...8192 ~= count else { respond(connection, 403); return }
            if bytes.count < end + count {
                if complete { connection.cancel() } else { read(connection, bytes: bytes) }
                return
            }
            let body = Data(bytes[end...])
            guard body.count == count, let dict = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  Set(dict.keys).isSubset(of: ["action", "ticket", "client", "revision", "takeID"]),
                  let req = try? JSONDecoder().decode(DeskRequest.self, from: body),
                  ["pair", "status", "start", "pause", "resume", "stop", "arm", "disarm", "delete"].contains(req.action),
                  (req.action == "delete") == (req.takeID != nil)
            else { respond(connection, 400, cors: true); return }
            Task { @MainActor in
                do { respond(connection, 200, body: try JSONEncoder().encode(dispatch(req)), cors: true) }
                catch {
                    let data = try? JSONEncoder().encode(["message": error.localizedDescription])
                    respond(connection, 409, body: data ?? Data(), cors: true)
                }
            }
        }
    }

    private func respond(_ conn: NWConnection, _ status: Int, body: Data = Data(), cors: Bool = false) {
        var lines = ["HTTP/1.1 \(status) \([200:"OK",204:"No Content",400:"Bad Request",403:"Forbidden",409:"Conflict"][status] ?? "Error")",
                     "Connection: close", "Cache-Control: no-store", "Content-Type: application/json",
                     "X-Content-Type-Options: nosniff", "Content-Length: \(body.count)"]
        if cors {
            lines += ["Access-Control-Allow-Origin: null", "Vary: Origin", "Access-Control-Allow-Methods: POST",
                      "Access-Control-Allow-Headers: Content-Type, X-Huiting-Desk", "Access-Control-Allow-Private-Network: true"]
        }
        conn.send(content: Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body,
                  completion: .contentProcessed { _ in conn.cancel() })
    }
}

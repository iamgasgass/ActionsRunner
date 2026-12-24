import Foundation
import Network

/// Serve un solo file su 127.0.0.1, il tempo necessario perché LiveContainer lo scarichi.
final class IPAServer: @unchecked Sendable {
    private let file: URL
    private let name: String
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ipa-server")
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private static let chunk = 256 << 10
    private static let maxHeader = 16 << 10

    init(file: URL) throws {
        self.file = file
        name = file.lastPathComponent
        let parameters = NWParameters.tcp
        // Solo da questo dispositivo: la rete locale non vede la porta.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Avvia l'ascolto e restituisce la porta assegnata.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            var pending: CheckedContinuation<UInt16, Error>? = continuation
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: pending?.resume(returning: listener.port?.rawValue ?? 0); pending = nil
                case .failed(let error), .waiting(let error): pending?.resume(throwing: error); pending = nil
                case .cancelled: pending?.resume(throwing: CancellationError()); pending = nil
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.async { [self] in
            listener.cancel()
            connections.values.forEach { $0.cancel() }
            connections = [:]
        }
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.connections[id] = nil
            default: break
            }
        }
        connection.start(queue: queue)
        readHeader(connection, Data())
    }

    private func readHeader(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxHeader) { [weak self] data, _, done, error in
            guard let self, error == nil else { connection.cancel(); return }
            let all = received + (data ?? Data())
            if let end = all.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(connection, String(decoding: all[..<end.lowerBound], as: UTF8.self))
            } else if done || all.count > Self.maxHeader {
                connection.cancel()
            } else {
                self.readHeader(connection, all)
            }
        }
    }

    private func respond(_ connection: NWConnection, _ header: String) {
        let request = header.prefix { $0 != "\r\n" && $0 != "\r" }.split(separator: " ")
        let path = request.count > 1 ? String(request[1].prefix { $0 != "?" }).removingPercentEncoding : nil
        guard request.count > 1, ["GET", "HEAD"].contains(request[0]), path == "/" + name, let handle = try? FileHandle(forReadingFrom: file),
              let size = try? handle.seekToEnd(), (try? handle.seek(toOffset: 0)) != nil else {
            finish(connection, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(size)\r\nConnection: close\r\n\r\n"
        guard request[0] == "GET" else { finish(connection, head); return }
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            if error == nil { self?.send(handle, connection) } else { connection.cancel() }
        })
    }

    private func finish(_ connection: NWConnection, _ text: String) {
        connection.send(content: Data(text.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func send(_ handle: FileHandle, _ connection: NWConnection) {
        guard let data = try? handle.read(upToCount: Self.chunk), !data.isEmpty else {
            try? handle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error == nil { self?.send(handle, connection) } else { connection.cancel() }
        })
    }
}

import Darwin
import Foundation
import Network

final class LocalWebServer {
    struct Status: Equatable {
        var isRunning = false
        var viewers = 0
        var broadcasting = false
        var lastError: String?
    }

    static let httpPort: UInt16 = 8080
    static let webSocketPort: UInt16 = 8081
    private let appGroupID = StreamSettings.appGroupID
    private let socketName = "sm.sock"

    var onStatusChange: ((Status) -> Void)?

    private final class Client {
        let connection: NWConnection
        var pendingBytes = 0
        var needsKeyframe = true
        init(_ connection: NWConnection) { self.connection = connection }
    }

    private let queue = DispatchQueue(label: "sm.server", qos: .userInteractive)
    private var httpListener: NWListener?
    private var webSocketListener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]
    private var heartbeat: DispatchSourceTimer?

    private var acceptSource: DispatchSourceRead?
    private var readSource: DispatchSourceRead?
    private var extensionFD: Int32 = -1
    private var inbox = Data()
    private var gop: [Data] = []
    private var gopBytes = 0

    private var status = Status() {
        didSet {
            guard status != oldValue else { return }
            let snapshot = status
            DispatchQueue.main.async { [weak self] in self?.onStatusChange?(snapshot) }
        }
    }

    func start() {
        queue.async {
            guard !self.status.isRunning else { return }
            do {
                try self.startIPC()
                self.httpListener = try self.makeListener(port: Self.httpPort, webSocket: false)
                self.webSocketListener = try self.makeListener(port: Self.webSocketPort, webSocket: true)
                self.startHeartbeat()
                self.status.lastError = nil
                self.status.isRunning = true
            } catch {
                self.shutDown()
                self.status.lastError = error.localizedDescription
            }
        }
    }

    func stop() {
        queue.async { self.shutDown() }
    }

    private func shutDown() {
        httpListener?.cancel()
        webSocketListener?.cancel()
        httpListener = nil
        webSocketListener = nil
        clients.values.forEach { $0.connection.cancel() }
        clients.removeAll()
        heartbeat?.cancel()
        heartbeat = nil
        closeExtension()
        acceptSource?.cancel()
        acceptSource = nil
        status = Status()
    }

    private func makeListener(port: UInt16, webSocket: Bool) throws -> NWListener {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5

        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        parameters.serviceClass = .interactiveVideo

        if webSocket {
            let options = NWProtocolWebSocket.Options()
            options.autoReplyPing = true
            options.maximumMessageSize = 1024
            parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        }

        let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                self?.shutDown()
                self?.status.lastError = "Porta \(port): \(error.localizedDescription)"
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            if webSocket { self.accept(webSocket: connection) }
            else { self.serveHTTP(connection) }
        }
        listener.start(queue: queue)
        return listener
    }

    private func serveHTTP(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data())
        queue.asyncAfter(deadline: .now() + 10) { connection.cancel() }
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                self?.respond(to: buffer, on: connection)
            } else if error == nil && !isComplete && buffer.count < 16_384 {
                self?.receiveRequest(connection, buffer: buffer)
            } else {
                connection.cancel()
            }
        }
    }

    private func respond(to request: Data, on connection: NWConnection) {
        let line = String(decoding: request, as: UTF8.self)
            .components(separatedBy: "\r\n").first ?? ""
        let parts = line.split(separator: " ")
        let path = parts.count > 1 ? parts[1].split(separator: "?").first.map(String.init) : nil
        let found = parts.first == "GET" && (path == "/" || path == "/index.html")

        let body = Data((found ? WebClientHTML.page(webSocketPort: Self.webSocketPort)
                               : "Not found").utf8)
        let head = [
            "HTTP/1.1 \(found ? "200 OK" : "404 Not Found")",
            "Content-Type: \(found ? "text/html" : "text/plain"); charset=utf-8",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "Connection: close",
            "", ""
        ].joined(separator: "\r\n")

        connection.send(content: Data(head.utf8) + body, contentContext: .finalMessage,
                        isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func accept(webSocket connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let client = Client(connection)
                self.clients[id] = client
                self.status.viewers = self.clients.count
                self.replay(to: client)
                self.receiveCommands(from: client)
            case .failed, .waiting:
                connection.cancel()
            case .cancelled:
                self.clients[id] = nil
                self.status.viewers = self.clients.count
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receiveCommands(from client: Client) {
        client.connection.receiveMessage { [weak self, weak client] data, context, _, error in
            guard let self, let client else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            if error != nil || metadata == nil || metadata?.opcode == .close {
                client.connection.cancel()
                return
            }
            if data == Data("k".utf8) { self.replay(to: client) }
            self.receiveCommands(from: client)
        }
    }

    private func replay(to client: Client) {
        client.needsKeyframe = gop.isEmpty
        gop.forEach { transmit($0, to: client) }
        requestKeyframe()
    }

    private func transmit(_ data: Data, to client: Client,
                          opcode: NWProtocolWebSocket.Opcode = .binary) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "sm", metadata: [metadata])
        client.pendingBytes += data.count
        client.connection.send(content: data, contentContext: context, isComplete: true,
                               completion: .contentProcessed { [weak client] error in
            client?.pendingBytes -= data.count
            if error != nil { client?.connection.cancel() }
        })
    }

    private func broadcast(_ packet: Data) {
        let isKeyframe = packet[packet.startIndex + 5] == 1
        if isKeyframe {
            gop = [packet]
            gopBytes = packet.count
        } else if !gop.isEmpty {
            gop.append(packet)
            gopBytes += packet.count
            if gopBytes > 6_000_000 { gop = [] }
        }

        for client in clients.values {
            if client.needsKeyframe && !isKeyframe { continue }
            if client.pendingBytes > 3_000_000 {
                client.needsKeyframe = true
                continue
            }
            client.needsKeyframe = false
            transmit(packet, to: client)
        }
    }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.clients.values.forEach {
                self.transmit(Data("hb".utf8), to: $0, opcode: .text)
            }
        }
        timer.resume()
        heartbeat = timer
    }

    private func startIPC() throws {
        func failure(_ message: String) -> NSError {
            NSError(domain: "ScreenMirror", code: Int(errno),
                    userInfo: [NSLocalizedDescriptionKey: "\(message) (errno \(errno))"])
        }
        guard let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else {
            throw failure("App Group não configurado")
        }
        let path = container.appendingPathComponent(socketName).path

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw failure("Caminho do socket demasiado longo")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

        unlink(path)
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw failure("socket") }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(descriptor, 1) == 0 else {
            let error = failure("bind/listen")
            Darwin.close(descriptor)
            throw error
        }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)

        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptExtension(on: descriptor) }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
        acceptSource = source
    }

    private func acceptExtension(on listener: Int32) {
        let descriptor = Darwin.accept(listener, nil, nil)
        guard descriptor >= 0 else { return }
        closeExtension()
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        extensionFD = descriptor
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.readFromExtension() }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
        readSource = source
        status.broadcasting = true
    }

    private func readFromExtension() {
        guard extensionFD >= 0 else { return }
        var chunk = [UInt8](repeating: 0, count: 65_536)
        let count = Darwin.read(extensionFD, &chunk, chunk.count)
        if count > 0 {
            inbox.append(chunk, count: count)
            parsePackets()
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            closeExtension()
        }
    }

    private func parsePackets() {
        var offset = 0
        while inbox.count - offset >= 16 {
            let base = inbox.startIndex + offset
            let size = inbox[base..<base + 4].reduce(0) { $0 << 8 | Int($1) }
            guard size <= 4_000_000 else {
                closeExtension()
                return
            }
            guard inbox.count - offset >= 16 + size else { break }
            broadcast(inbox.subdata(in: base..<base + 16 + size))
            offset += 16 + size
        }
        inbox.removeSubrange(inbox.startIndex..<inbox.startIndex + offset)
    }

    private func requestKeyframe() {
        guard extensionFD >= 0 else { return }
        var command: UInt8 = 1
        _ = Darwin.send(extensionFD, &command, 1, 0)
    }

    private func closeExtension() {
        readSource?.cancel()
        readSource = nil
        extensionFD = -1
        inbox = Data()
        gop = []
        clients.values.forEach { $0.needsKeyframe = true }
        status.broadcasting = false
    }
}

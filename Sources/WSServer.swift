import Foundation
import Network
import CryptoKit

/// 极简 HTTP + RFC6455 WebSocket 服务端。
/// 只做三件事：发接收端页面、升级 /stream 为 WebSocket、按 OpenXPlay 的 24 字节头广播二进制帧。
final class WSServer {

    enum Event {
        case listening(UInt16)
        case stop
        case clientCount(Int)
        case touch([TouchContact])
        case key(code: UInt8, down: Bool)
        case log(String)
    }

    struct TouchContact {
        let id: UInt8
        let pressed: Bool
        let x: Double   // 0...1
        let y: Double
    }

    var onEvent: ((Event) -> Void)?

    private let queue = DispatchQueue(label: "com.wandou.carplaybridge.server")
    private var listener: NWListener?
    private var clients: [WSClient] = []
    private(set) var port: UInt16 = 6975

    // MARK: - Lifecycle

    func start(port: UInt16) {
        stop()
        self.port = port
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.includePeerToPeer = true
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            l.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.onEvent?(.listening(port))
                    self.onEvent?(.log("服务已启动，端口 \(port)"))
                case .failed(let err):
                    self.onEvent?(.log("监听失败: \(err.localizedDescription)"))
                    self.onEvent?(.stop)
                case .cancelled:
                    self.onEvent?(.stop)
                default:
                    break
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            l.start(queue: queue)
            listener = l
        } catch {
            onEvent?(.log("无法启动监听: \(error.localizedDescription)"))
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        queue.async { [weak self] in
            guard let self else { return }
            for c in self.clients { c.conn.cancel() }
            self.clients.removeAll()
            self.onEvent?(.clientCount(0))
        }
    }

    // MARK: - 连接处理

    private func accept(_ conn: NWConnection) {
        let client = WSClient(conn: conn)
        clients.append(client)
        conn.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .failed, .cancelled:
                self.remove(client)
            default:
                break
            }
        }
        conn.start(queue: queue)
        readHTTP(client)
    }

    private func remove(_ client: WSClient) {
        clients.removeAll { $0 === client }
        let wsCount = clients.filter { $0.isWebSocket }.count
        onEvent?(.clientCount(wsCount))
        onEvent?(.log("客户端断开，剩余 WS 连接 \(wsCount)"))
    }

    private func readHTTP(_ client: WSClient) {
        client.conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.onEvent?(.log("读取失败: \(error.localizedDescription)"))
                client.conn.cancel(); return
            }
            if let data { client.httpBuf.append(data) }
            guard let marker = client.httpBuf.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete { client.conn.cancel() } else { self.readHTTP(client) }
                return
            }
            let head = client.httpBuf.subdata(in: 0..<marker.lowerBound)
            let rest = client.httpBuf.subdata(in: marker.upperBound..<client.httpBuf.count)
            client.httpBuf.removeAll(keepingCapacity: true)
            self.handleRequest(client, head: head, body: rest)
        }
    }

    private func handleRequest(_ client: WSClient, head: Data, body: Data) {
        let text = String(decoding: head, as: UTF8.self)
        let lines = text.split(separator: "\r\n", omittingEmptySubsequences: false).map(String.init)
        guard let requestLine = lines.first else { client.conn.cancel(); return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { client.conn.cancel(); return }
        let path = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }

        if (headers["upgrade"] ?? "").lowercased() == "websocket" {
            guard let key = headers["sec-websocket-key"] else {
                respond(client, status: "400 Bad Request", body: Data()); return
            }
            let accept = Self.webSocketAccept(key)
            let handshake = [
                "HTTP/1.1 101 Switching Protocols",
                "Upgrade: websocket",
                "Connection: Upgrade",
                "Sec-WebSocket-Accept: \(accept)",
                "", ""
            ].joined(separator: "\r\n")
            client.conn.send(content: Data(handshake.utf8), completion: .contentProcessed { _ in })
            client.isWebSocket = true
            let wsCount = clients.filter { $0.isWebSocket }.count
            onEvent?(.clientCount(wsCount))
            onEvent?(.log("车机已接入 WebSocket，连接数 \(wsCount)"))
            if let hello = helloText {
                sendFrame(client, opcode: 0x1, payload: Array(hello.utf8))
            }
            if !body.isEmpty { client.wsBuffer.append(body) }
            readWS(client)
            return
        }

        switch path {
        case "/", "/index.html", "/live":
            serveIndex(client)
        case "/health":
            let count = clients.filter { $0.isWebSocket }.count
            let json = "{\"ok\":true,\"clients\":\(count),\"port\":\(port)}"
            respond(client, status: "200 OK", body: Data(json.utf8), contentType: "application/json")
        default:
            respond(client, status: "404 Not Found", body: Data("not found".utf8), contentType: "text/plain")
        }
    }

    private func serveIndex(_ client: WSClient) {
        guard let dir = Bundle.main.url(forResource: "web", withExtension: nil) else {
            respond(client, status: "500 Internal Server Error", body: Data("bundle missing".utf8))
            return
        }
        let file = dir.appendingPathComponent("index.html")
        guard let html = try? Data(contentsOf: file) else {
            respond(client, status: "404 Not Found", body: Data("index.html missing".utf8))
            return
        }
        respond(client, status: "200 OK", body: html, contentType: "text/html; charset=utf-8")
    }

    private func respond(_ client: WSClient, status: String, body: Data, contentType: String = "text/plain; charset=utf-8") {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        var packet = Data(head.utf8)
        packet.append(body)
        client.conn.send(content: packet, completion: .contentProcessed { _ in client.conn.cancel() })
    }

    // MARK: - WebSocket 读取

    private func readWS(_ client: WSClient) {
        client.conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.onEvent?(.log("WS 断开: \(error.localizedDescription)"))
                client.conn.cancel(); return
            }
            if let data { client.wsBuffer.append(data) }
            self.drainWSFrames(client)
            if isComplete { client.conn.cancel() } else { self.readWS(client) }
        }
    }

    private func drainWSFrames(_ client: WSClient) {
        var buf = client.wsBuffer
        var consumed = 0
        while true {
            let remaining = buf.count - consumed
            guard remaining >= 2 else { break }
            let b0 = buf[buf.startIndex + consumed]
            let b1 = buf[buf.startIndex + consumed + 1]
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var length = Int(b1 & 0x7F)
            var offset = consumed + 2

            if length == 126 {
                guard buf.count - offset >= 2 else { break }
                length = Int(buf[buf.startIndex + offset]) << 8 | Int(buf[buf.startIndex + offset + 1])
                offset += 2
            } else if length == 127 {
                guard buf.count - offset >= 8 else { break }
                var l: UInt64 = 0
                for i in 0..<8 { l = (l << 8) | UInt64(buf[buf.startIndex + offset + i]) }
                length = Int(l); offset += 8
            }
            var maskKey = [UInt8](repeating: 0, count: 4)
            if masked {
                guard buf.count - offset >= 4 else { break }
                for i in 0..<4 { maskKey[i] = buf[buf.startIndex + offset + i] }
                offset += 4
            }
            guard buf.count - offset >= length else { break }
            var payload = [UInt8](buf[(buf.startIndex + offset)..<(buf.startIndex + offset + length)])
            if masked { for i in 0..<length { payload[i] ^= maskKey[i % 4] } }
            consumed = offset + length

            switch opcode {
            case 0x8:
                client.conn.cancel(); return
            case 0x9:
                sendFrame(client, opcode: 0xA, payload: payload)
            case 0x1, 0x2:
                handleFrame(payload)
            default:
                break
            }
        }
        if consumed > 0 { buf.removeFirst(consumed); client.wsBuffer = buf }
    }

    /// 解析 24 字节头 + payload（对齐 OpenXPlay-Stream 的 wire 格式）
    private func handleFrame(_ bytes: [UInt8]) {
        guard bytes.count >= 24 else { return }
        let kind = bytes[0]
        let flags = bytes[2]
        var pts: Int64 = 0
        for i in (0..<8).reversed() { pts = (pts << 8) | Int64(bytes[8 + i]) }
        let payload = Array(bytes[24...])

        switch kind {
        case 16: // Touch
            guard let first = payload.first else { return }
            let count = Int(first)
            guard payload.count >= 1 + count * 6 else { return }
            var contacts: [TouchContact] = []
            for i in 0..<count {
                let o = 1 + i * 6
                let id = payload[o]
                let pressed = payload[o + 1] == 1
                let x = Double(UInt16(payload[o + 2]) | UInt16(payload[o + 3]) << 8) / 65535.0
                let y = Double(UInt16(payload[o + 4]) | UInt16(payload[o + 5]) << 8) / 65535.0
                contacts.append(TouchContact(id: id, pressed: pressed, x: x, y: y))
            }
            onEvent?(.touch(contacts))
        case 17: // Key
            guard payload.count == 3 else { return }
            onEvent?(.key(code: payload[0], down: payload[2] == 1))
        default:
            break
        }
        _ = (flags, pts)
    }

    // MARK: - 发送

    /// 广播一帧视频：kind=1，flags bit0=关键帧
    func broadcastVideo(_ annexb: Data, ptsUs: Int64, key: Bool) {
        let header = Self.header(kind: 1, stream: 0, flags: key ? 1 : 0, sequence: nextSequence(), ptsUs: ptsUs)
        var packet = header
        packet.append(annexb)
        queue.async { [weak self] in
            guard let self else { return }
            for c in self.clients where c.isWebSocket {
                self.sendFrame(c, opcode: 0x2, payload: [UInt8](packet))
            }
        }
    }

    /// 记录并广播 hello（编码参数），新客户端接入时补发
    func setHello(_ text: String) {
        helloText = text
        broadcastText(text)
    }

    /// 广播文本帧（hello / 状态）
    func broadcastText(_ text: String) {
        let payload = Array(text.utf8)
        queue.async { [weak self] in
            guard let self else { return }
            for c in self.clients where c.isWebSocket {
                self.sendFrame(c, opcode: 0x1, payload: payload)
            }
        }
    }

    private var helloText: String?

    private var sequenceCounter: UInt32 = 0
    private func nextSequence() -> UInt32 {
        objc_sync_enter(self)
        sequenceCounter = sequenceCounter &+ 1
        let s = sequenceCounter
        objc_sync_exit(self)
        return s
    }

    private func sendFrame(_ client: WSClient, opcode: UInt8, payload: [UInt8]) {
        var frame: [UInt8] = [0x80 | opcode]
        let n = payload.count
        if n < 126 {
            frame.append(UInt8(n))
        } else if n <= 0xFFFF {
            frame.append(126)
            frame.append(UInt8((n >> 8) & 0xFF))
            frame.append(UInt8(n & 0xFF))
        } else {
            frame.append(127)
            var len = UInt64(n)
            var tmp: [UInt8] = []
            for _ in 0..<8 { tmp.append(UInt8(len & 0xFF)); len >>= 8 }
            frame.append(contentsOf: tmp.reversed())
        }
        frame.append(contentsOf: payload)
        client.conn.send(content: Data(frame), completion: .contentProcessed { _ in })
    }

    // MARK: - 工具

    static func header(kind: UInt8, stream: UInt8, flags: UInt8, sequence: UInt32, ptsUs: Int64) -> Data {
        var d = Data(count: 24)
        d[0] = kind
        d[1] = stream
        d[2] = flags
        d[3] = 0
        d[4] = UInt8(sequence & 0xFF)
        d[5] = UInt8((sequence >> 8) & 0xFF)
        d[6] = UInt8((sequence >> 16) & 0xFF)
        d[7] = UInt8((sequence >> 24) & 0xFF)
        var pts = UInt64(bitPattern: ptsUs)
        for i in 0..<8 {
            d[8 + i] = UInt8(pts & 0xFF)
            pts >>= 8
        }
        let clock = UInt64(DispatchTime.now().uptimeNanoseconds / 1000)
        var c = clock
        for i in 0..<8 {
            d[16 + i] = UInt8(c & 0xFF)
            c >>= 8
        }
        return d
    }

    static func webSocketAccept(_ key: String) -> String {
        let magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data((key + magic).utf8))
        return Data(digest).base64EncodedString()
    }
}

final class WSClient {
    let conn: NWConnection
    var isWebSocket = false
    var httpBuf = Data()
    var wsBuffer = Data()
    init(conn: NWConnection) { self.conn = conn }
}

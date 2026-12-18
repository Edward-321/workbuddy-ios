import Foundation
import Network

/// 极简 HTTP/1.1 服务器：只服务 /v1/* 的 OpenAI 兼容端点。
/// 用 Network.framework 的 NWListener，绑定 127.0.0.1 或 0.0.0.0。
/// 在 iOS 上可以长时间跑（巨魔环境下无后台杀进程限制；自签环境需要 keepAlive 音频或引导式访问）。
final class HTTPServer {

    /// 响应类型：整包 or 流式（SSE 透传）。
    enum HTTPResponse {
        case full(Int, [String: String], Data)
        /// driver(emit, finish)：emit 发一块数据（自动分块编码），finish 结束响应并关闭连接
        case stream(Int, [String: String], (@escaping (Data) -> Void, @escaping () -> Void) -> Void)
    }

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "wb.http", attributes: .concurrent)
    private let stateLock = NSLock()
    private var _isRunning = false
    private(set) var isRunning: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isRunning }
        set { stateLock.lock(); _isRunning = newValue; stateLock.unlock() }
    }
    private(set) var port: UInt16 = 8788

    /// 路由回调：(method, path, headers, body) -> HTTPResponse
    var handler: ((String, String, [String: String], Data) -> HTTPResponse)?
    /// 日志回调
    var onLog: ((String) -> Void)?

    enum ServerError: Error {
        case nw(Error)
    }

    func start(port: UInt16, bindAll: Bool) throws {
        stop()
        self.port = port

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = false
        // 只监听回环时用 loopback；需要局域网时用 any + 不限制接口
        if bindAll {
            params.requiredInterfaceType = .other
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.any),
                                                     port: NWEndpoint.Port(rawValue: port)!)
        } else {
            params.requiredInterfaceType = .loopback
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback),
                                                     port: NWEndpoint.Port(rawValue: port)!)
        }

        do {
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.isRunning = true
                    self?.onLog?("网关已启动，监听 \(bindAll ? "0.0.0.0" : "127.0.0.1"):\(port)")
                case .failed(let e):
                    self?.isRunning = false
                    self?.onLog?("[错误] 监听失败: \(e.localizedDescription)")
                default:
                    break
                }
            }
            l.start(queue: queue)
            self.listener = l
        } catch {
            throw ServerError.nw(error)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    // MARK: - 连接处理

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        readRequest(conn, buffer: Data())
    }

    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isDone, error in
            guard let self else { return }
            if let error {
                self.onLog?("[错误] 读取失败: \(error.localizedDescription)")
                conn.cancel()
                return
            }
            var buf = buffer
            if let data { buf.append(data) }

            guard let headerEnd = Self.findHeaderEnd(buf) else {
                if isDone { conn.cancel() } else { self.readRequest(conn, buffer: buf) }
                return
            }

            let headerData = buf.prefix(headerEnd)
            let headStr = String(decoding: headerData, as: UTF8.self)
            let lines = headStr.components(separatedBy: "\r\n")
            guard let first = lines.first else { conn.cancel(); return }
            let parts = first.split(separator: " ").map(String.init)
            guard parts.count >= 2 else { conn.cancel(); return }
            let method = parts[0]
            let path = parts[1].components(separatedBy: "?").first ?? parts[1]

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let idx = line.firstIndex(of: ":") {
                    let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                    headers[k] = v
                }
            }

            let bodyStart = headerEnd + 4
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            let bodySoFar = buf.suffix(from: bodyStart)

            if bodySoFar.count < contentLength {
                self.readRequest(conn, buffer: buf)
                return
            }

            let body = Data(bodySoFar.prefix(contentLength))
            let resp = self.handler?(method, path, headers, body)
                ?? .full(404, [:], Data())

            switch resp {
            case .full(let status, let respHeaders, let respBody):
                self.send(conn, status: status, headers: respHeaders, body: respBody)
            case .stream(let status, let respHeaders, let driver):
                self.sendStream(conn, status: status, headers: respHeaders, driver: driver)
            }
        }
    }

    private static func findHeaderEnd(_ data: Data) -> Int? {
        let pattern: [UInt8] = [13, 10, 13, 10] // \r\n\r\n
        guard data.count >= 4 else { return nil }
        let bytes = [UInt8](data)
        var i = 0
        while i <= bytes.count - 4 {
            if bytes[i] == pattern[0], bytes[i+1] == pattern[1],
               bytes[i+2] == pattern[2], bytes[i+3] == pattern[3] {
                return i
            }
            i += 1
        }
        return nil
    }

    private func send(_ conn: NWConnection, status: Int, headers: [String: String], body: Data) {
        var h = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        var allHeaders = headers
        allHeaders["Content-Length"] = "\(body.count)"
        allHeaders["Connection"] = "close"
        allHeaders["Access-Control-Allow-Origin"] = "*"
        if allHeaders["Content-Type"] == nil {
            allHeaders["Content-Type"] = "application/json; charset=utf-8"
        }
        for (k, v) in allHeaders { h += "\(k): \(v)\r\n" }
        h += "\r\n"

        var out = Data(h.utf8)
        out.append(body)

        conn.send(content: out, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    /// 流式响应：HTTP/1.1 chunked。emit 可在任意线程多次调用；finish 幂等。
    private func sendStream(_ conn: NWConnection, status: Int, headers: [String: String],
                            driver: @escaping (@escaping (Data) -> Void, @escaping () -> Void) -> Void) {
        var allHeaders = headers
        allHeaders["Transfer-Encoding"] = "chunked"
        allHeaders["Cache-Control"] = "no-cache"
        allHeaders["X-Accel-Buffering"] = "no"
        allHeaders["Connection"] = "close"
        allHeaders["Access-Control-Allow-Origin"] = "*"
        if allHeaders["Content-Type"] == nil {
            allHeaders["Content-Type"] = "text/event-stream; charset=utf-8"
        }
        var h = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (k, v) in allHeaders { h += "\(k): \(v)\r\n" }
        h += "\r\n"

        let lock = NSLock()
        var closed = false

        let emit: (Data) -> Void = { data in
            guard !data.isEmpty else { return }
            lock.lock()
            if closed { lock.unlock(); return }
            lock.unlock()
            var frame = Data("\(String(data.count, radix: 16))\r\n".utf8)
            frame.append(data)
            frame.append(contentsOf: [13, 10])
            conn.send(content: frame, completion: .contentProcessed { _ in })
        }
        let finish: () -> Void = {
            lock.lock()
            if closed { lock.unlock(); return }
            closed = true
            lock.unlock()
            conn.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { _ in
                conn.cancel()
            })
        }

        conn.send(content: Data(h.utf8), completion: .contentProcessed { _ in
            driver(emit, finish)
        })
    }

    private static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 429: return "Too Many Requests"
        case 502: return "Bad Gateway"
        default:  return "Internal Server Error"
        }
    }
}

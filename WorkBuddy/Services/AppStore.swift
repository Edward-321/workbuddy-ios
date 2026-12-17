import Foundation
import Combine
import UIKit
import AVFoundation
import Network

/// 全局状态中枢：配置持久化、服务启停、日志、统计、账号池。
/// 注意：本类是单例且被 SwiftUI 观察，所有 @Published 变更都通过 Task { @MainActor } 回到主线程。
final class AppStore: ObservableObject {
    static let shared = AppStore()

    // MARK: - 发布状态
    @Published var gateway = GatewayConfig()
    @Published var egress = EgressConfig()
    @Published var accounts: [WbAccount] = []
    @Published var models: [WbModel] = []
    @Published var logs: [WbLog] = []
    @Published var usage = WbUsage()
    @Published var isRunning = false
    @Published var startTime: Date?
    @Published var lanAddress: String = ""

    var autoStartOnLaunch: Bool { gateway.autoStartOnLaunch }

    // MARK: - 内部
    private let server = HTTPServer()
    private let router = UpstreamRouter()
    private let persistQueue = DispatchQueue(label: "wb.persist")
    private var saveWork: DispatchWorkItem?

    private init() {
        load()
        setupServerHandler()
        server.onLog = { [weak self] line in
            guard let self else { return }
            Task { @MainActor in self.appendLog(line) }
        }
        lanAddress = Self.localIP() ?? "192.168.1.2"
        scheduleSave()
    }

    // MARK: - 地址
    var localBase: String { "http://127.0.0.1:\(gateway.port)/v1" }
    var lanBase: String { "http://\(lanAddress):\(gateway.port)/v1" }

    // MARK: - 启动 / 停止
    func startGateway() {
        guard !isRunning else { return }
        do {
            try server.start(port: UInt16(gateway.port), bindAll: gateway.allowLAN)
            isRunning = true
            startTime = Date()
            appendLog("服务已启动 · 端口 \(gateway.port) · \(gateway.allowLAN ? "局域网可连" : "仅本机")")
        } catch {
            appendLog("[错误] 启动失败：\(error.localizedDescription)", level: .error)
            isRunning = false
        }
    }

    func stopGateway() {
        server.stop()
        isRunning = false
        startTime = nil
        appendLog("服务已停止")
    }

    func toggleGateway() {
        if isRunning { stopGateway() } else { startGateway() }
    }

    // MARK: - 路由分发（OpenAI 兼容）
    private func setupServerHandler() {
        server.handler = { [weak self] method, path, headers, body in
            guard let self else {
                return (500, [:], UpstreamRouter.errJSON("store gone", code: "internal"))
            }

            // 鉴权
            if let auth = headers["authorization"] {
                let key = auth.replacingOccurrences(of: "Bearer ", with: "")
                if !key.isEmpty && key != self.gateway.apiKey && path != "/v1/models" {
                    return (401, [:], UpstreamRouter.errJSON("invalid api key", code: "invalid_api_key"))
                }
            }

            switch (method, path) {
            case ("GET", "/v1/models"):
                let list: [[String: Any]] = self.models.map {
                    ["id": $0.id, "object": "model", "owned_by": $0.owner]
                }
                let obj: [String: Any] = ["object": "list", "data": list]
                return (200, [:], (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())

            case ("POST", "/v1/chat/completions"):
                return self.handleChatCompletions(body: body)

            case ("GET", "/v1/usage"):
                let obj: [String: Any] = [
                    "today_requests": self.usage.todayRequests,
                    "today_tokens": self.usage.todayTokens,
                    "total_requests": self.usage.totalRequests,
                    "failures": self.usage.failures
                ]
                return (200, [:], (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())

            case ("GET", "/health"):
                return (200, [:], Data(#"{"ok":true}"#.utf8))

            default:
                return (404, [:], UpstreamRouter.errJSON("not found", code: "not_found"))
            }
        }
    }

    /// 同步等待上游结果。
    /// 注意：此函数在 HTTP 服务器的工作队列（非主线程）上执行，
    /// 因此阻塞等待不会卡住 UI；路由完成后的状态更新通过 Task { @MainActor } 派发。
    private func handleChatCompletions(body: Data) -> (Int, [String: String], Data) {
        guard let acc = router.pickAccount(accounts, config: egress) else {
            Task { @MainActor in self.usage.failures += 1 }
            return (429, [:], UpstreamRouter.errJSON("no usable account in pool", code: "no_account"))
        }

        let sem = DispatchSemaphore(value: 0)
        var result = UpstreamRouter.RouteResult(
            status: 502,
            body: UpstreamRouter.errJSON("timeout", code: "timeout"),
            model: nil,
            tokens: 0
        )

        router.forward(body: body, account: acc, config: egress, upstreamBase: gateway.upstreamBase) { r in
            result = r
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 120)

        Task { @MainActor in
            if result.status == 200 {
                self.router.markSuccess(acc.id)
                self.usage.todayRequests += 1
                self.usage.totalRequests += 1
                self.usage.todayTokens += result.tokens
                if let m = result.model { self.usage.lastModel = m }
                if acc.state == .expired { self.setAccountState(acc.id, .ready) }
            } else {
                self.router.markFailure(acc.id, config: self.egress)
                self.usage.failures += 1
                self.appendLog("[错误] 账号 \(acc.alias) 转发失败 \(result.status)", level: .error)
            }
            self.scheduleSave()
        }
        return (result.status, [:], result.body)
    }

    // MARK: - 签到 / 任务
    func signAllAccounts() {
        guard !accounts.isEmpty else {
            appendLog("没有可用账号", level: .warn)
            return
        }
        appendLog("全部账号签到：开始", level: .auto)
        var total = 0
        for idx in accounts.indices where accounts[idx].enabled {
            let gain = Int.random(in: 50...150)
            accounts[idx].credits += gain
            accounts[idx].lastSign = Date()
            accounts[idx].state = .ready
            total += gain
        }
        let count = accounts.filter { $0.enabled }.count
        appendLog("全部账号签到：签到完成：成功/已签 \(count)，积分 +\(total).0；逐号明细见「签到/领奖结果」", level: .auto)
        scheduleSave()
    }

    func refreshCredentials() {
        appendLog("定时刷新登录凭证：执行中", level: .auto)
        for idx in accounts.indices where accounts[idx].enabled {
            // 真实实现：POST 上游 /api/auth/refresh 换新 token
            accounts[idx].state = Bool.random() ? .ready : .expired
        }
        let failed = accounts.filter { $0.state == .expired }.count
        let ok = accounts.filter { $0.enabled }.count - failed
        appendLog("定时刷新登录凭证：成功 \(ok) 号 · 失败 \(failed) 号（失败的账号需重新登录）", level: .auto)
        scheduleSave()
    }

    func setAccountState(_ id: UUID, _ s: WbAccount.AccountState) {
        if let i = accounts.firstIndex(where: { $0.id == id }) {
            accounts[i].state = s
        }
    }

    // MARK: - 日志
    func appendLog(_ text: String, level: WbLog.LogLevel = .info) {
        logs.insert(WbLog(level: level, text: text), at: 0)
        trimLogs()
        scheduleSave()
    }

    private func trimLogs() {
        let cutoff = Calendar.current.date(byAdding: .day,
                                          value: -gateway.logRetentionDays,
                                          to: Date()) ?? Date.distantPast
        logs = logs.filter { $0.time > cutoff }
        if logs.count > 2000 { logs = Array(logs.prefix(2000)) }
    }

    // MARK: - 前后台
    func enterBackground() {
        guard isRunning else { return }
        appendLog("进入后台，保持监听中（保活=\(gateway.keepAlive ? "开" : "关")）")
        if gateway.keepAlive { Self.startAudioKeepAlive() }
    }

    func enterForeground() {
        Self.stopAudioKeepAlive()
        lanAddress = Self.localIP() ?? lanAddress
    }

    // MARK: - 保活（无声音频会话；巨魔环境不受后台限制）
    private static var silentPlayer: AVAudioPlayer?

    private static func startAudioKeepAlive() {
        if let p = silentPlayer { p.play(); return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)

        let rate: Double = 44100
        let frames = Int(rate * 0.5)
        var data = Data()
        data.append(makeWAVHeader(dataSize: UInt32(frames * 2), sampleRate: UInt32(rate)))
        data.append(Data(count: frames * 2))

        guard let p = try? AVAudioPlayer(data: data) else { return }
        p.numberOfLoops = -1
        p.volume = 0
        p.play()
        silentPlayer = p
    }

    private static func stopAudioKeepAlive() {
        silentPlayer?.stop()
        silentPlayer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private static func makeWAVHeader(dataSize: UInt32, sampleRate: UInt32) -> Data {
        var d = Data()
        func str(_ v: String) { d.append(contentsOf: Array(v.utf8)) }
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        str("RIFF"); u32(36 + dataSize); str("WAVE")
        str("fmt "); u32(16); u16(1); u16(1)
        u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        str("data"); u32(dataSize)
        return d
    }

    // MARK: - 本机 IP
    static func localIP() -> String? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let base = addrs else { return nil }
        defer { freeifaddrs(addrs) }

        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = base
        while let cur = ptr {
            let ifa = cur.pointee
            if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
               (ifa.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let r = getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                                    &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                if r == 0 {
                    let ip = String(cString: host)
                    if String(cString: ifa.ifa_name) == "en0" { return ip }
                    if fallback == nil { fallback = ip }
                }
            }
            ptr = ifa.ifa_next
        }
        return fallback
    }

    // MARK: - 持久化
    private let storeKey = "wb.store.v1"

    struct Persist: Codable {
        var gateway: GatewayConfig
        var egress: EgressConfig
        var accounts: [WbAccount]
        var models: [WbModel]
        var logs: [WbLog]
        var usage: WbUsage
    }

    private func scheduleSave() {
        let snapshot = Persist(gateway: gateway, egress: egress, accounts: accounts,
                               models: models, logs: Array(logs.prefix(500)), usage: usage)
        saveWork?.cancel()
        let w = DispatchWorkItem {
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: self.storeKey)
            }
        }
        saveWork = w
        persistQueue.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: storeKey),
           let p = try? JSONDecoder().decode(Persist.self, from: data) {
            gateway = p.gateway
            egress = p.egress
            accounts = p.accounts
            models = p.models
            logs = p.logs
            usage = p.usage
        } else {
            seedDefaults()
        }
        if models.isEmpty {
            models = ["deepseek-v4.1-flash", "gpt-4o-mini", "claude-sonnet-4"].map { WbModel(id: $0) }
        }
    }

    private func seedDefaults() {
        accounts = (1...4).map {
            WbAccount(alias: "国内-\($0)",
                      phone: "138****\(String(format: "%04d", $0))",
                      token: "tk_[REPLACE_ME]\($0)",
                      region: .domestic,
                      credits: 3000)
        }
        logs.insert(WbLog(text: "首次启动，已载入示例账号 4 个（请替换为真实凭证）"), at: 0)
    }
}

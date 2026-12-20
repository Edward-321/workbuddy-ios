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
    @Published var taskBusy = false
    @Published var sites: [SiteCheckin] = []

    var autoStartOnLaunch: Bool { gateway.autoStartOnLaunch }

    // MARK: - 内部
    private let server = HTTPServer()
    private let router = UpstreamRouter()
    private let persistQueue = DispatchQueue(label: "wb.persist")
    private var saveWork: DispatchWorkItem?

    private init() {
        load()
        loadSites()
        setupServerHandler()
        server.onLog = { [weak self] line in
            guard let self else { return }
            Task { @MainActor in self.appendLog(line) }
        }
        lanAddress = Self.localIP() ?? "192.168.1.2"
        scheduleSave()
        if gateway.autoSignIn { updateAutoSignSchedule() }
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
                return .full(500, [:], UpstreamRouter.errJSON("store gone", code: "internal"))
            }

            // 鉴权
            if let auth = headers["authorization"] {
                let key = auth.replacingOccurrences(of: "Bearer ", with: "")
                if !key.isEmpty && key != self.gateway.apiKey && path != "/v1/models" {
                    return .full(401, [:], UpstreamRouter.errJSON("invalid api key", code: "invalid_api_key"))
                }
            }

            switch (method, path) {
            case ("GET", "/v1/models"):
                let list: [[String: Any]] = self.models.map {
                    ["id": $0.id, "object": "model", "owned_by": $0.owner]
                }
                let obj: [String: Any] = ["object": "list", "data": list]
                return .full(200, [:], (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())

            case ("POST", "/v1/chat/completions"):
                return self.handleChatCompletions(body: body)

            case ("GET", "/v1/usage"):
                let obj: [String: Any] = [
                    "today_requests": self.usage.todayRequests,
                    "today_tokens": self.usage.todayTokens,
                    "total_requests": self.usage.totalRequests,
                    "failures": self.usage.failures
                ]
                return .full(200, [:], (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())

            case ("GET", "/health"):
                return .full(200, [:], Data(#"{"ok":true}"#.utf8))

            default:
                return .full(404, [:], UpstreamRouter.errJSON("not found", code: "not_found"))
            }
        }
    }

    /// OpenAI 兼容 chat 入口：直连模式 = WorkBuddy 上游 SSE 透传；否则转发到上游地址
    private func handleChatCompletions(body: Data) -> HTTPServer.HTTPResponse {
        guard let acc = router.pickAccount(accounts, config: egress) else {
            Task { @MainActor in self.usage.failures += 1 }
            return .full(429, [:], UpstreamRouter.errJSON("no usable account in pool", code: "no_account"))
        }
        if gateway.directMode {
            return directChat(acc: acc, body: body)
        }
        return forwardChat(acc: acc, body: body)
    }

    /// 转发模式：把请求转发到 gateway.upstreamBase（OpenAI 兼容，外部 workbuddy2api 等）
    private func forwardChat(acc: WbAccount, body: Data) -> HTTPServer.HTTPResponse {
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
        return .full(result.status, [:], result.body)
    }

    /// 直连模式：选中的账号凭证直接打 WorkBuddy 官方 /v2/chat/completions，
    /// 上游 SSE 帧逐帧规范化后以 chunked 透传给客户端。
    private func directChat(acc: WbAccount, body: Data) -> HTTPServer.HTTPResponse {
        let c = creds(for: acc)
        guard let req = WorkBuddyAPI.shared.chatRequest(c, body: body) else {
            return .full(400, [:], UpstreamRouter.errJSON("invalid request body", code: "bad_request"))
        }
        let accId = acc.id
        let alias = acc.alias
        return .stream(200, ["Content-Type": "text/event-stream; charset=utf-8"], { emit, finish in
            Task {
                var gotDone = false
                var tokens = 0
                let ssePrefix = Data("data: ".utf8)
                let sseSuffix = Data("\n\n".utf8)
                let doneFrame = Data("data: [DONE]\n\n".utf8)
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: req)
                    var activeBytes = bytes
                    if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                        var errData = Data()
                        for try await b in bytes { errData.append(b) }
                        let errText = String(decoding: errData, as: UTF8.self)
                        
                        // 触发 11128 / unapproved channel：自动使用中性 Degraded 提示词改写后重试一次
                        let isBlocked = errText.contains("11128") || errText.lowercased().contains("unapproved channel") || errText.lowercased().contains("illegal api invocation")
                        if isBlocked {
                            Task { @MainActor in
                                self.appendLog("[自动] \(alias) 触发 11128 通道限制，正在尝试降级提示词重试...", level: .warn)
                            }
                            let degradedBody = WorkBuddyAPI.prepareChatBody(body, useDegradedPrompt: true)
                            if let retryReq = WorkBuddyAPI.shared.chatRequest(c, body: degradedBody),
                               let (rBytes, rResp) = try? await URLSession.shared.bytes(for: retryReq),
                               let rHttp = rResp as? HTTPURLResponse, rHttp.statusCode == 200 {
                                activeBytes = rBytes
                            } else {
                                Task { @MainActor in
                                    self.router.markFailure(accId, config: self.egress)
                                    self.usage.failures += 1
                                    self.appendLog("[错误] \(alias) 降级重试仍失败 \(http.statusCode): \(errText.prefix(150))", level: .error)
                                }
                                let payload: [String: Any] = ["error": [
                                    "message": "upstream http \(http.statusCode): \(errText.prefix(300))",
                                    "type": "upstream_error", "code": "\(http.statusCode)"
                                ]]
                                if let d = try? JSONSerialization.data(withJSONObject: payload) {
                                    emit(ssePrefix + d + sseSuffix)
                                }
                                emit(doneFrame)
                                finish()
                                return
                            }
                        } else {
                            Task { @MainActor in
                                self.router.markFailure(accId, config: self.egress)
                                self.usage.failures += 1
                                self.appendLog("[错误] \(alias) 直连失败 \(http.statusCode): \(errText.prefix(150))", level: .error)
                            }
                            let payload: [String: Any] = ["error": [
                                "message": "upstream http \(http.statusCode): \(errText.prefix(300))",
                                "type": "upstream_error", "code": "\(http.statusCode)"
                            ]]
                            if let d = try? JSONSerialization.data(withJSONObject: payload) {
                                emit(ssePrefix + d + sseSuffix)
                            }
                            emit(doneFrame)
                            finish()
                            return
                        }
                    }
                    var line = Data()
                    for try await byte in activeBytes {
                        if byte == 10 {   // \n
                            let text = String(decoding: line, as: UTF8.self)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            line = Data()
                            guard text.hasPrefix("data:") else { continue }
                            let payload = text.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            if payload == "[DONE]" {
                                emit(doneFrame)
                                gotDone = true
                                continue
                            }
                            guard let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { continue }
                            if obj["error"] != nil {
                                if let d = try? JSONSerialization.data(withJSONObject: obj) {
                                    emit(ssePrefix + d + sseSuffix)
                                }
                                continue
                            }
                            if let usage = obj["usage"] as? [String: Any] {
                                if let t = usage["total_tokens"] as? Int { tokens = t }
                            }
                            let norm = WorkBuddyAPI.normalizeChunk(obj)
                            if let d = try? JSONSerialization.data(withJSONObject: norm) {
                                emit(ssePrefix + d + sseSuffix)
                            }
                        } else if byte != 13 {
                            line.append(byte)
                        }
                    }
                    if !gotDone { emit(doneFrame) }
                    Task { @MainActor in
                        self.router.markSuccess(accId)
                        self.usage.todayRequests += 1
                        self.usage.totalRequests += 1
                        self.usage.todayTokens += tokens
                        self.scheduleSave()
                    }
                } catch {
                    let payload: [String: Any] = ["error": [
                        "message": error.localizedDescription, "type": "upstream_error"
                    ]]
                    if let d = try? JSONSerialization.data(withJSONObject: payload) {
                        emit(ssePrefix + d + sseSuffix)
                    }
                    emit(doneFrame)
                    Task { @MainActor in
                        self.router.markFailure(accId, config: self.egress)
                        self.usage.failures += 1
                        self.appendLog("[错误] \(alias) 直连流失败: \(error.localizedDescription)", level: .error)
                    }
                }
                finish()
            }
        })
    }

    // MARK: - 凭证快照
    func creds(for acc: WbAccount) -> WBCreds {
        WBCreds(accessToken: acc.token,
                refreshToken: acc.refreshToken,
                uid: acc.uid,
                enterpriseId: acc.enterpriseId,
                domain: acc.domain,
                realm: WBCreds.detect(domain: acc.domain, realm: acc.realm))
    }

    /// token 临近过期（< 2h）先刷新；sessionDead 标记账号失效并返回 nil。
    /// RT 反重放：逐账号串行刷新，绝不并发双刷同一账号。
    private func ensureFreshToken(_ idx: Int) async -> WBCreds? {
        let acc = accounts[idx]
        guard !acc.token.isEmpty else { return nil }
        let needRefresh = acc.expiresAt > 0
            && acc.expiresAt - Date().timeIntervalSince1970 < 2 * 3600
            && !acc.refreshToken.isEmpty
        if needRefresh {
            appendLog("[自动] \(acc.alias)：token 临近过期，先刷新", level: .auto)
            switch await WorkBuddyAPI.shared.refreshToken(creds(for: acc)) {
            case .refreshed(let t):
                accounts[idx].token = t.accessToken
                if !t.refreshToken.isEmpty { accounts[idx].refreshToken = t.refreshToken }
                if !t.domain.isEmpty { accounts[idx].domain = t.domain }
                if t.expiresIn > 0 && t.expiresIn < 10 * 365 * 24 * 3600 {
                    accounts[idx].expiresAt = Date().timeIntervalSince1970 + t.expiresIn
                }
            case .sessionDead:
                accounts[idx].state = .expired
                appendLog("[错误] \(acc.alias)：刷新失败（会话失效 12153），需重新导入凭证", level: .error)
                return nil
            case .failed(let e):
                appendLog("[警告] \(acc.alias)：token 刷新失败（\(e)），继续用旧 token 尝试", level: .warn)
            }
        }
        return creds(for: accounts[idx])
    }

    // MARK: - 签到（真实：daily-checkin + 余额）
    func signAllAccounts() {
        guard !taskBusy else {
            appendLog("上一个任务还在执行，稍候再试", level: .warn)
            return
        }
        guard !accounts.isEmpty else {
            appendLog("没有可用账号", level: .warn)
            return
        }
        taskBusy = true
        appendLog("全部账号签到：开始", level: .auto)
        Task { @MainActor in
            defer { taskBusy = false }
            var ok = 0, already = 0, fail = 0
            for i in accounts.indices where accounts[i].enabled {
                guard i < accounts.count else { continue }
                let alias = accounts[i].alias
                guard let c = await ensureFreshToken(i) else { fail += 1; continue }
                switch await WorkBuddyAPI.shared.dailyCheckin(c) {
                case .ok:
                    ok += 1
                    accounts[i].lastSign = Date()
                    accounts[i].state = .ready
                case .already:
                    already += 1
                    accounts[i].lastSign = Date()
                case .failed(let e):
                    fail += 1
                    appendLog("[错误] \(alias) 签到失败：\(e)", level: .error)
                }
                if let res = await WorkBuddyAPI.shared.userResource(c) {
                    accounts[i].credits = res.remain
                }
            }
            let count = accounts.filter { $0.enabled }.count
            appendLog("全部账号签到：成功/已签 \(ok + already)/\(count)（成功 \(ok) · 已签 \(already) · 失败 \(fail)）；余额已同步", level: .auto)
            scheduleSave()
        }
    }

    // MARK: - 刷新凭证（真实：token/refresh 端点）
    func refreshCredentials() {
        guard !taskBusy else {
            appendLog("上一个任务还在执行，稍候再试", level: .warn)
            return
        }
        taskBusy = true
        appendLog("定时刷新登录凭证：执行中", level: .auto)
        Task { @MainActor in
            defer { taskBusy = false }
            var ok = 0, dead = 0, fail = 0
            for i in accounts.indices where accounts[i].enabled {
                guard i < accounts.count else { continue }
                let alias = accounts[i].alias
                switch await WorkBuddyAPI.shared.refreshToken(creds(for: accounts[i])) {
                case .refreshed(let t):
                    accounts[i].token = t.accessToken
                    if !t.refreshToken.isEmpty { accounts[i].refreshToken = t.refreshToken }
                    if !t.domain.isEmpty { accounts[i].domain = t.domain }
                    if t.expiresIn > 0 && t.expiresIn < 10 * 365 * 24 * 3600 {
                        accounts[i].expiresAt = Date().timeIntervalSince1970 + t.expiresIn
                    }
                    accounts[i].state = .ready
                    ok += 1
                case .sessionDead:
                    accounts[i].state = .expired
                    dead += 1
                    appendLog("[错误] \(alias)：凭证失效（12153），需重新导入", level: .error)
                case .failed(let e):
                    fail += 1
                    appendLog("[错误] \(alias) 刷新失败：\(e)", level: .error)
                }
            }
            appendLog("定时刷新登录凭证：成功 \(ok) 号 · 失效 \(dead) 号 · 失败 \(fail) 号", level: .auto)
            scheduleSave()
        }
    }

    // MARK: - 刷新余额（真实：get-user-resource）
    func refreshBalances() {
        guard !taskBusy else {
            appendLog("上一个任务还在执行，稍候再试", level: .warn)
            return
        }
        taskBusy = true
        appendLog("刷新账号余额：执行中", level: .auto)
        Task { @MainActor in
            defer { taskBusy = false }
            var ok = 0
            for i in accounts.indices where accounts[i].enabled {
                guard i < accounts.count else { continue }
                guard let c = await ensureFreshToken(i) else { continue }
                if let res = await WorkBuddyAPI.shared.userResource(c) {
                    accounts[i].credits = res.remain
                    ok += 1
                }
            }
            appendLog("刷新账号余额：成功 \(ok) 号", level: .auto)
            scheduleSave()
        }
    }

    // MARK: - 凭证导入（workbuddy-*.json，单个或数组）
    @discardableResult
    func importCredentials(_ text: String) -> Int {
        let parsed = WorkBuddyAPI.parseAuthJSON(text)
        guard !parsed.isEmpty else {
            appendLog("导入失败：未识别出凭证（需要 login.sh 导出的 workbuddy-*.json 格式）", level: .error)
            return 0
        }
        var added = 0, updated = 0
        for p in parsed {
            if let i = accounts.firstIndex(where: { !$0.uid.isEmpty && $0.uid == p.uid }) {
                accounts[i].token = p.accessToken
                accounts[i].refreshToken = p.refreshToken
                accounts[i].enterpriseId = p.enterpriseId
                accounts[i].domain = p.domain
                accounts[i].realm = p.realmRaw
                accounts[i].expiresAt = p.expiresAt
                accounts[i].state = .ready
                updated += 1
            } else {
                let region: WbAccount.AccountRegion =
                    WBCreds.detect(domain: p.domain, realm: p.realmRaw) == .global ? .overseas : .domestic
                accounts.append(WbAccount(
                    alias: p.nickname.isEmpty ? "WB-\(p.uid.prefix(8))" : p.nickname,
                    phone: p.uid,
                    token: p.accessToken,
                    refreshToken: p.refreshToken,
                    uid: p.uid,
                    enterpriseId: p.enterpriseId,
                    domain: p.domain,
                    realm: p.realmRaw,
                    expiresAt: p.expiresAt,
                    region: region,
                    state: .ready))
                added += 1
            }
        }
        appendLog("导入凭证：新增 \(added) · 更新 \(updated)", level: .auto)
        scheduleSave()
        return parsed.count
    }

    // MARK: - OAuth 登录入池
    func addLoggedInAccount(token: WBTokenPair, uid: String, enterpriseId: String,
                            nickname: String, realmRaw: String) {
        let expiresAt = Date().timeIntervalSince1970 + (token.expiresIn > 0 ? token.expiresIn : 0)
        if let i = accounts.firstIndex(where: { !$0.uid.isEmpty && $0.uid == uid }) {
            accounts[i].token = token.accessToken
            accounts[i].refreshToken = token.refreshToken
            accounts[i].enterpriseId = enterpriseId
            accounts[i].domain = token.domain
            accounts[i].realm = realmRaw
            accounts[i].expiresAt = expiresAt
            accounts[i].state = .ready
            appendLog("[登录] \(nickname.isEmpty ? uid : nickname) 凭证已更新")
        } else {
            let region: WbAccount.AccountRegion = realmRaw == "global" ? .overseas : .domestic
            accounts.append(WbAccount(
                alias: nickname.isEmpty ? "WB-\(uid.prefix(8))" : nickname,
                phone: uid,
                token: token.accessToken,
                refreshToken: token.refreshToken,
                uid: uid,
                enterpriseId: enterpriseId,
                domain: token.domain,
                realm: realmRaw,
                expiresAt: expiresAt,
                region: region,
                state: .ready))
            appendLog("[登录] \(nickname.isEmpty ? uid : nickname) 已加入账号池")
        }
        scheduleSave()
    }

    /// 单账号签到 + 余额同步（OAuth 登录成功后调用）
    func checkinAccount(uid: String) {
        guard !taskBusy else {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await checkinAccountAsync(uid: uid)
            }
            return
        }
        Task { @MainActor in await checkinAccountAsync(uid: uid) }
    }

    private func checkinAccountAsync(uid: String) async {
        guard let i = accounts.firstIndex(where: { $0.uid == uid && $0.enabled }) else { return }
        taskBusy = true
        defer { taskBusy = false }
        guard let c = await ensureFreshToken(i) else { return }
        let alias = accounts[i].alias
        switch await WorkBuddyAPI.shared.dailyCheckin(c) {
        case .ok:
            accounts[i].lastSign = Date()
            accounts[i].state = .ready
            appendLog("[登录] \(alias)：签到成功")
        case .already:
            accounts[i].lastSign = Date()
            appendLog("[登录] \(alias)：今天已签到")
        case .failed(let e):
            appendLog("[错误] \(alias) 签到失败：\(e)", level: .error)
        }
        if let res = await WorkBuddyAPI.shared.userResource(c) {
            accounts[i].credits = res.remain
            appendLog("[登录] \(alias)：余额 \(res.remain)")
        }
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
        runAutoSignIfDue()
    }

    // MARK: - 自动签到（真实接口，开关 + 每天定时）
    private var autoSignTimer: Timer?
    private let autoSignDayKey = "wb.autoSign.day"

    private var todayKey: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    /// 开关变化 / 启动时调用：重建定时器并立即检查是否到点
    func updateAutoSignSchedule() {
        autoSignTimer?.invalidate()
        autoSignTimer = nil
        guard gateway.autoSignIn else {
            appendLog("[自动] 自动签到已关闭", level: .auto)
            return
        }
        appendLog("[自动] 自动签到已开启：每天 \(String(format: "%02d", gateway.autoSignInHour)):00 后自动调用真实签到接口", level: .auto)
        let t = Timer(timeInterval: 600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.runAutoSignIfDue() }
        }
        RunLoop.main.add(t, forMode: .common)
        autoSignTimer = t
        runAutoSignIfDue()
    }

    /// 到点且今天未执行过 → 对全部启用账号跑真实签到（含余额同步）+ 其他站点签到
    func runAutoSignIfDue() {
        guard gateway.autoSignIn else { return }
        guard !taskBusy else { return }
        let hasAccounts = !accounts.isEmpty
        let hasSites = sites.contains { $0.enabled }
        guard hasAccounts || hasSites else { return }
        guard UserDefaults.standard.string(forKey: autoSignDayKey) != todayKey else { return }
        let hour = Calendar.current.component(.hour, from: Date())
        let target = min(max(gateway.autoSignInHour, 0), 23)
        guard hour >= target else { return }
        UserDefaults.standard.set(todayKey, forKey: autoSignDayKey)
        appendLog("[自动] 自动签到触发（计划时间 \(String(format: "%02d", target)):00）", level: .auto)
        if hasAccounts { signAllAccounts() }
        siteCheckinAll()
    }

    // MARK: - 其他站点签到（星驰 / New API）
    private let sitesKey = "wb.sites.v1"

    private func loadSites() {
        if let data = UserDefaults.standard.data(forKey: sitesKey),
           let list = try? JSONDecoder().decode([SiteCheckin].self, from: data), !list.isEmpty {
            sites = list
        } else {
            sites = SiteCheckin.presets()
        }
    }

    func persistSites() {
        if let data = try? JSONEncoder().encode(sites) {
            UserDefaults.standard.set(data, forKey: sitesKey)
        }
    }

    func updateSiteTokens(id: UUID, token: String, refresh: String) {
        guard let i = sites.firstIndex(where: { $0.id == id }) else { return }
        guard !token.isEmpty else { return }   // 关闭/抓取失败不清空已有令牌
        sites[i].token = token
        if !refresh.isEmpty { sites[i].refresh = refresh }
        sites[i].lastStatus = "令牌已获取，点「立即签到」测试"
        persistSites()
        appendLog("[站点] \(sites[i].name) 令牌已更新", level: .auto)
    }

    /// 添加站点账号（同站多号：名称自动编号）
    func addSite(kind: String, name: String, baseURL: String) {
        var n = sites.filter { $0.kind == kind && $0.baseURL == baseURL }.count
        let suffix = n > 0 ? " \(n + 1)" : ""
        var s = SiteCheckin(kind: kind, name: name + suffix, baseURL: baseURL)
        s.detail = baseURL
        sites.append(s)
        persistSites()
        appendLog("[站点] 已添加 \(s.name)，请登录获取令牌", level: .auto)
        n += 1
    }

    func siteCheckinNow(id: UUID) {
        Task { @MainActor in
            await performSiteCheckin(id: id)
        }
    }

    func siteCheckinAll() {
        Task { @MainActor in
            for s in sites where s.enabled {
                await performSiteCheckin(id: s.id)
            }
        }
    }

    private func performSiteCheckin(id: UUID) async {
        guard let i = sites.firstIndex(where: { $0.id == id }) else { return }
        let site = sites[i]
        let out = await SiteCheckinService.shared.checkin(site)
        guard let j = sites.firstIndex(where: { $0.id == id }) else { return }
        sites[j].lastStatus = out.message
        sites[j].lastCheck = Date()
        if let t = out.token, !t.isEmpty { sites[j].token = t }
        if let r = out.refresh, !r.isEmpty { sites[j].refresh = r }
        if out.ok || out.already { sites[j].lastDay = Self.beijingDay() }
        persistSites()
        appendLog("[站点] \(sites[j].name)：\(out.message)", level: out.ok || out.already ? .auto : .error)
    }

    static func beijingDay() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)
        return f.string(from: Date())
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
    private let storeKey = "wb.store.v2"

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
        // 不再预置模拟账号：账号池只放真实登录/导入的凭证
        accounts = []
        logs.insert(WbLog(level: .auto, text: "欢迎使用：到「账号」页点「登录 WorkBuddy 账号」完成真实登录"), at: 0)
    }
}

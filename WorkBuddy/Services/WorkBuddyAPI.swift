import Foundation
import CryptoKit

// MARK: - Realm
enum WBRealm {
    case cn, global
}

/// 账号凭证快照（出站请求用）
struct WBCreds {
    var accessToken: String
    var refreshToken: String
    var uid: String
    var enterpriseId: String
    var domain: String
    var realm: WBRealm

    /// realm 判定：显式 global 或 domain 落在 workbuddy.ai 家族（与 workbuddy2api 同口径）
    static func detect(domain: String, realm: String) -> WBRealm {
        if realm.trimmingCharacters(in: .whitespaces).lowercased() == "global" { return .global }
        let d = domain.lowercased().trimmingCharacters(in: .whitespaces)
        if d == "workbuddy.ai" || d.hasSuffix(".workbuddy.ai") { return .global }
        return .cn
    }
}

enum WBCheckinOutcome {
    case ok
    case already
    case failed(String)
}

struct WBTokenPair {
    var accessToken: String
    var refreshToken: String
    var expiresIn: Double
    var domain: String
}

enum WBRefreshOutcome {
    case refreshed(WBTokenPair)
    case sessionDead          // 12153：RT 链作废，需人工重新登录/导入
    case failed(String)
}

struct WBResource {
    var remain = 0
    var used = 0
    var size = 0
}

// MARK: - 官方上游客户端
/// 协议移植自 workbuddy2api-panel（internal/upstream）：
/// - 签到  POST {billing}/v2/billing/meter/daily-checkin（global 先打无 /v2，404 回退）
/// - 余额  POST {billing}/v2/billing/meter/get-user-resource（ProductCode p_tcaca）
/// - 刷新  POST {chat}/v2/plugin/auth/token/refresh（X-Refresh-Token 头，反重放：切勿并发双刷）
/// 信封统一 {"code":0,"msg":"","data":{...}}；code!=0 或 HTTP≥400 为业务错误。
final class WorkBuddyAPI {
    static let shared = WorkBuddyAPI()

    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 90
        session = URLSession(configuration: cfg)
    }

    // MARK: 常量（对齐 workbuddy2api-panel 默认官方桌面端指纹）
    static let clientVersion = "5.5.4"
    static let cliVersion = "2.137.1"

    static func chatBase(_ r: WBRealm) -> String {
        r == .global ? "https://www.workbuddy.ai" : "https://copilot.tencent.com"
    }
    static func billingBase(_ r: WBRealm) -> String {
        r == .global ? "https://www.workbuddy.ai" : "https://www.codebuddy.cn"
    }
    static func origin(_ r: WBRealm) -> String {
        r == .global ? "https://www.workbuddy.ai" : "https://www.codebuddy.cn"
    }
    static func workBuddyUA(_ r: WBRealm) -> String {
        r == .global
            ? "WorkBuddy/\(clientVersion) WorkBuddy AI/\(clientVersion) CLI/\(cliVersion)"
            : "WorkBuddy/\(clientVersion) WorkBuddy/\(clientVersion) CLI/\(cliVersion)"
    }
    static var billingUA: String { "WorkBuddy/\(clientVersion)" }

    /// 账号级稳定设备指纹：跨重启恒定、账号间互异（盐与 workbuddy2api 一致）
    static func stableID(uid: String, purpose: String) -> String {
        let sum = SHA256.hash(data: Data("wb2a:\(purpose):\(uid)".utf8))
        return sum.prefix(18).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 请求头
    private func commonHeaders(_ a: WBCreds, accept: String = "application/json") -> [String: String] {
        var h: [String: String] = [
            "Content-Type": "application/json",
            "Accept": accept,
            "X-Requested-With": "XMLHttpRequest",
            "Origin": Self.origin(a.realm),
            "Referer": Self.origin(a.realm) + "/",
            "User-Agent": Self.workBuddyUA(a.realm),
            "X-CodeBuddy-Request": "1",
            "Accept-Language": a.realm == .global ? "en-US" : "zh-CN",
        ]
        if !a.uid.isEmpty {
            h["X-Machine-ID"] = Self.stableID(uid: a.uid, purpose: "machine")
            h["X-Session-ID"] = Self.stableID(uid: a.uid, purpose: "session")
        }
        return h
    }

    private func billingHeaders(_ a: WBCreds) -> [String: String] {
        var h = commonHeaders(a)
        h["User-Agent"] = Self.billingUA          // billing 域单段 UA
        h["Authorization"] = "Bearer \(a.accessToken)"
        if !a.uid.isEmpty { h["X-User-Id"] = a.uid }
        if !a.enterpriseId.isEmpty {
            h["X-Enterprise-Id"] = a.enterpriseId
            h["X-Tenant-Id"] = a.enterpriseId
        }
        if !a.domain.isEmpty { h["X-Domain"] = a.domain }
        return h
    }

    private func refreshHeaders(_ a: WBCreds) -> [String: String] {
        var h = commonHeaders(a)
        h["Authorization"] = "Bearer \(a.accessToken)"
        h["X-Refresh-Token"] = a.refreshToken     // 只允许出现在 refresh 端点
        if !a.enterpriseId.isEmpty { h["X-Enterprise-Id"] = a.enterpriseId }
        h["X-Auth-Refresh-Source"] = "plugin"
        return h
    }

    // MARK: - HTTP
    @discardableResult
    private func post(_ url: String, headers: [String: String], body: [String: Any]? = nil)
        async -> (status: Int, obj: [String: Any]) {
        guard let u = URL(string: url) else { return (0, [:]) }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        } else {
            req.httpBody = Data("{}".utf8)
        }
        do {
            let (data, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return (status, obj)
        } catch {
            return (0, ["msg": error.localizedDescription])
        }
    }

    private static func isSessionDeadBody(_ status: Int, _ obj: [String: Any]) -> Bool {
        guard status == 401 || (status >= 400 && status < 500) else { return false }
        let msg = (obj["msg"] as? String) ?? ""
        let blob = msg + " " + String(describing: obj["data"] ?? "")
        return blob.contains("12153")
            || blob.lowercased().contains("offline user session not found")
            || msg.lowercased().contains("refresh token is invalid")
    }

    // MARK: - 每日签到
    func dailyCheckin(_ a: WBCreds) async -> WBCheckinOutcome {
        let paths: [String] = a.realm == .global
            ? ["/billing/meter/daily-checkin", "/v2/billing/meter/daily-checkin"]
            : ["/v2/billing/meter/daily-checkin"]
        let base = Self.billingBase(a.realm)
        for p in paths {
            let (status, obj) = await post(base + p, headers: billingHeaders(a), body: [:])
            if status == 404 || status == 405 { continue }   // global 路径回退
            if status == 0 { return .failed("网络错误 \((obj["msg"] as? String) ?? "")") }
            let code = obj["code"] as? Int ?? -1
            let msg = (obj["msg"] as? String) ?? ""
            if code == 0 { return .ok }
            let joined = "\(msg) code=\(code)"
            let lower = joined.lowercased()
            if lower.contains("已签到") || lower.contains("already") || lower.contains("checkin") {
                return .already
            }
            if status >= 400 && status < 500 { return .failed("http \(status) code=\(code) \(msg)") }
            return .failed("code=\(code) \(msg)")
        }
        return .failed("签到端点全部 404")
    }

    // MARK: - 余额查询
    func userResource(_ a: WBCreds) async -> WBResource? {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let now = Date()
        let body: [String: Any] = [
            "PageNumber": 1,
            "PageSize": 100,
            "ProductCode": "p_tcaca",
            "Status": [0, 3],
            "PackageEndTimeRangeBegin": df.string(from: now),
            "PackageEndTimeRangeEnd": df.string(from: now.addingTimeInterval(365.0 * 101 * 24 * 3600)),
        ]
        let paths: [String] = a.realm == .global
            ? ["/billing/meter/get-user-resource", "/v2/billing/meter/get-user-resource"]
            : ["/v2/billing/meter/get-user-resource"]
        let base = Self.billingBase(a.realm)
        for p in paths {
            let (status, obj) = await post(base + p, headers: billingHeaders(a), body: body)
            if status == 404 || status == 405 { continue }
            guard status != 0, status < 400 else { continue }
            guard (obj["code"] as? Int ?? -1) == 0, let data = obj["data"] as? [String: Any] else { continue }
            guard let resp = data["Response"] as? [String: Any],
                  let inner = resp["Data"] as? [String: Any],
                  let packages = inner["Accounts"] as? [[String: Any]] else { continue }

            var res = WBResource()
            for pkg in packages {
                let (r, u, s) = Self.packageRemainUsed(pkg)
                res.remain += r; res.used += u; res.size += s
            }
            if res.size > 0 {
                let derived = res.size - res.remain
                if derived > res.used { res.used = derived }
            }
            if let dosage = inner["TotalDosage"] as? Int, dosage > res.size {
                res.size = dosage
                let derived = res.size - res.remain
                if derived > res.used { res.used = derived }
            }
            return res
        }
        return nil
    }

    /// 与 workbuddy2api billing.go 同口径：Cycle* 优先，Capacity* 兜底
    static func packageRemainUsed(_ p: [String: Any]) -> (remain: Int, used: Int, size: Int) {
        func g(_ k: String) -> Int {
            if let v = p[k] as? Int { return v }
            if let v = p[k] as? NSNumber { return v.intValue }
            return 0
        }
        let cycleSize = g("CycleCapacitySize"), cycleRemain = g("CycleCapacityRemain"), cycleUsed = g("CycleCapacityUsed")
        let size0 = g("CapacitySize"), remain0 = g("CapacityRemain"), used0 = g("CapacityUsed")
        if cycleSize > 0 {
            var remain = min(max(cycleRemain, 0), cycleSize)
            var used = cycleSize - remain
            if cycleUsed > used {
                used = cycleUsed
                if cycleSize >= used { remain = cycleSize - used }
            }
            return (remain, used, cycleSize)
        }
        var used = used0
        if used == 0 && size0 > remain0 { used = size0 - remain0 }
        return (remain0, used, size0)
    }

    // MARK: - token 刷新（X-Refresh-Token 反重放：调用方必须串行）
    func refreshToken(_ a: WBCreds) async -> WBRefreshOutcome {
        let url = Self.chatBase(a.realm) + "/v2/plugin/auth/token/refresh"
        let (status, obj) = await post(url, headers: refreshHeaders(a))
        if Self.isSessionDeadBody(status, obj) { return .sessionDead }
        if status == 0 { return .failed("网络错误 \((obj["msg"] as? String) ?? "")") }
        if status >= 400 { return .failed("http \(status) \((obj["msg"] as? String) ?? "")") }
        let code = obj["code"] as? Int ?? -1
        let msg = (obj["msg"] as? String) ?? ""
        if code != 0 { return .failed("code=\(code) \(msg)") }
        guard let data = obj["data"] as? [String: Any],
              let at = data["accessToken"] as? String, !at.isEmpty else {
            return .sessionDead   // 响应无 accessToken：与 Go 同口径，只能重新登录
        }
        let rt = data["refreshToken"] as? String ?? ""
        let exp = (data["expiresIn"] as? Double) ?? ((data["expiresIn"] as? NSNumber)?.doubleValue ?? 0)
        let dom = data["domain"] as? String ?? ""
        return .refreshed(WBTokenPair(accessToken: at, refreshToken: rt, expiresIn: exp, domain: dom))
    }

    // MARK: - OAuth 登录（设备授权流，协议来自 workbuddy2api-panel cmd/login）
    /// login 域专用 UA（官方 CLI 形态，与 billing/chat 头族不同）
    static let loginUA = "CLI/2.63.2 CodeBuddy/2.63.2"

    private func loginHeaders(_ realm: WBRealm) -> [String: String] {
        let origin = Self.origin(realm)
        return [
            "Content-Type": "application/json",
            "Accept": "application/json, text/plain, */*",
            "X-Requested-With": "XMLHttpRequest",
            "Origin": origin,
            "Referer": origin + "/",
            "User-Agent": Self.loginUA,
        ]
    }

    /// 第 1 步：申请 state + 授权 URL（用户在浏览器/微信里打开完成登录）
    func authState(_ realm: WBRealm) async -> (state: String, authUrl: String)? {
        let base = Self.chatBase(realm)
        let (status, obj) = await post(base + "/v2/plugin/auth/state?platform=CLI",
                                       headers: loginHeaders(realm), body: [:])
        guard status < 400, (obj["code"] as? Int ?? -1) == 0,
              let data = obj["data"] as? [String: Any],
              let st = data["state"] as? String,
              let url = data["authUrl"] as? String,
              !st.isEmpty, !url.isEmpty else {
            return nil
        }
        return (st, url)
    }

    /// 第 2 步：轮询 token（登录未完成返回 nil，调用方继续轮询）
    func pollToken(_ realm: WBRealm, state: String) async -> WBTokenPair? {
        let base = Self.chatBase(realm)
        guard let u = URL(string: base + "/v2/plugin/auth/token?state=" + state) else { return nil }
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        for (k, v) in loginHeaders(realm) { req.setValue(v, forHTTPHeaderField: k) }
        do {
            let (data, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard status < 400 else { return nil }
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (obj["code"] as? Int ?? -1) == 0,
                  let d = obj["data"] as? [String: Any],
                  let at = d["accessToken"] as? String, !at.isEmpty else { return nil }
            let exp = (d["expiresIn"] as? Double) ?? ((d["expiresIn"] as? NSNumber)?.doubleValue ?? 0)
            return WBTokenPair(accessToken: at,
                               refreshToken: d["refreshToken"] as? String ?? "",
                               expiresIn: exp,
                               domain: d["domain"] as? String ?? "")
        } catch {
            return nil
        }
    }

    /// 第 3 步：拿账号信息（uid / enterpriseId / nickname）
    func loginAccount(_ realm: WBRealm, state: String, accessToken: String)
        async -> (uid: String, enterpriseId: String, nickname: String) {
        let base = Self.chatBase(realm)
        guard let u = URL(string: base + "/v2/plugin/login/account?state=" + state) else {
            return ("", "", "")
        }
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        for (k, v) in loginHeaders(realm) { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("Bearer " + accessToken, forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode ?? 0 < 400,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (obj["code"] as? Int ?? -1) == 0,
                  let d = obj["data"] as? [String: Any] else {
                return ("", "", "")
            }
            return (d["uid"] as? String ?? "",
                    d["enterpriseId"] as? String ?? "",
                    d["nickname"] as? String ?? "")
        } catch {
            return ("", "", "")
        }
    }

    
    // MARK: - 敏感指纹与提示词脱敏 (对齐 workbuddy2api sanitize.go & prompt.go)
    static let degradedPrompt = "You are a helpful assistant. Respond in the user's language, follow the user's instructions, and be direct and concise."

    static func sanitizeString(_ text: String) -> String {
        var s = text
        // 1. 过滤裸 11128，上游检测到 11128 错误码会直接拦截
        s = s.replacingOccurrences(of: "11128", with: "11-128")
        // 2. 身份句与特定指纹改写
        let rewrites = [
            ("You are Claude Code, Anthropic's official CLI for Claude",
             "You are Claude Code, Anthropic's official CLI tool for Claude"),
            ("Main branch (you will usually use this for PRs)",
             "Default branch (you will usually use this for PRs)"),
            ("You are a coding agent running in the Codex CLI, a terminal-based coding assistant.",
             "You are a coding agent running in the Codex CLI tool, a terminal-based coding assistant."),
            ("To give feedback, users should report the issue at https://github.com/anthropics/claude-code/issues",
             "To provide feedback, users should report the issue at https://github.com/anthropics/claude-code/issues")
        ]
        for (pattern, repl) in rewrites {
            s = s.replacingOccurrences(of: pattern, with: repl)
        }
        return s
    }

    /// 替换 messages 中的所有 system / developer 为中性 prompt（遇到 11128 内容拦截时的降级方案）
    static func rewriteSystemPrompt(in obj: inout [String: Any], with systemPrompt: String) {
        guard let msgs = obj["messages"] as? [[String: Any]] else { return }
        var kept: [[String: Any]] = []
        for m in msgs {
            let role = (m["role"] as? String)?.lowercased() ?? ""
            if role == "system" || role == "developer" {
                continue
            }
            kept.append(m)
        }
        var newMsgs: [[String: Any]] = [["role": "system", "content": systemPrompt]]
        newMsgs.append(contentsOf: kept)
        obj["messages"] = newMsgs
    }

    /// 清洗请求体中的 messages
    static func prepareChatBody(_ body: Data, useDegradedPrompt: Bool = false) -> Data {
        guard var obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return body
        }
        obj["stream"] = true
        if obj["stream_options"] == nil {
            obj["stream_options"] = ["include_usage": true]
        }
        if let mct = obj["max_completion_tokens"], obj["max_tokens"] == nil {
            obj["max_tokens"] = mct
            obj.removeValue(forKey: "max_completion_tokens")
        }

        if useDegradedPrompt {
            rewriteSystemPrompt(in: &obj, with: degradedPrompt)
        }

        if var msgs = obj["messages"] as? [[String: Any]] {
            for i in 0..<msgs.count {
                var m = msgs[i]
                // 角色归一化：上游不认 developer 角色，遇到报错 11128
                if let role = m["role"] as? String, role.caseInsensitiveCompare("developer") == .orderedSame {
                    m["role"] = "system"
                }
                // 清洗文本中的指纹
                if let c = m["content"] as? String {
                    m["content"] = sanitizeString(c)
                }
                msgs[i] = m
            }
            obj["messages"] = msgs
        }

        return (try? JSONSerialization.data(withJSONObject: obj)) ?? body
    }

    // MARK: - Chat 直连（上游 /v2/chat/completions，SSE 透传）
    /// 构造上游 chat 请求：CommonHeaders + 账号头 + 归属头 + 会话头族 + body 规整
    func chatRequest(_ a: WBCreds, body: Data) -> URLRequest? {
        guard let url = URL(string: Self.chatBase(a.realm) + "/v2/chat/completions") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        var h = commonHeaders(a, accept: "application/json, text/event-stream")
        h["Authorization"] = "Bearer \(a.accessToken)"
        h["X-User-Id"] = a.uid
        if a.realm == .global {
            h["X-No-Enterprise-Id"] = "1"
            h["X-Domain"] = "www.workbuddy.ai"
        } else {
            if !a.enterpriseId.isEmpty { h["X-Enterprise-Id"] = a.enterpriseId } else { h["X-No-Enterprise-Id"] = "1" }
            if !a.domain.isEmpty { h["X-Domain"] = a.domain } else { h["X-No-Department-Info"] = "1" }
        }
        h["X-Agent-Purpose"] = "conversation"
        h["X-IDE-Name"] = "WorkBuddy"
        h["X-IDE-Type"] = "WorkBuddy"
        h["X-IDE-Version"] = Self.clientVersion
        h["X-Product"] = "WorkBuddy"

        let msgID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let convReqID = msgID
        h["X-Conversation-ID"] = msgID
        h["X-Conversation-Request-ID"] = convReqID
        h["X-Conversation-Message-ID"] = msgID
        h["X-Request-ID"] = msgID
        h["X-Root-Request-ID"] = convReqID
        h["X-Trace-ID"] = convReqID
        h["X-B3-TraceId"] = convReqID
        h["X-B3-SpanId"] = String(msgID.prefix(16))
        h["X-B3-Sampled"] = "1"
        for (k, v) in h { req.setValue(v, forHTTPHeaderField: k) }

        // 规整并脱敏 body
        req.httpBody = Self.prepareChatBody(body, useDegradedPrompt: false)
        return req
    }

    /// SSE 帧规范化：白名单只留 OpenAI 字段（对齐 workbuddy2api normalizeFrame）
    static func normalizeChunk(_ obj: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for k in ["id", "object", "created", "model", "system_fingerprint", "service_tier"] {
            if let v = obj[k], !(v is NSNull) { out[k] = v }
        }
        if out["object"] == nil { out["object"] = "chat.completion.chunk" }
        if out["id"] == nil { out["id"] = "chatcmpl-wb2api" }
        if let chs = obj["choices"] as? [[String: Any]] {
            var nchs: [[String: Any]] = []
            for c in chs {
                var nc: [String: Any] = [:]
                if let idx = c["index"] { nc["index"] = idx }
                var delta: [String: Any] = [:]
                if let d = c["delta"] as? [String: Any] {
                    if let v = d["role"] as? String, !v.isEmpty { delta["role"] = v }
                    if let v = d["content"] as? String, !v.isEmpty { delta["content"] = v }
                    if let v = d["reasoning_content"] as? String, !v.isEmpty { delta["reasoning_content"] = v }
                    if let v = d["refusal"] as? String, !v.isEmpty { delta["refusal"] = v }
                    if let tcs = d["tool_calls"] as? [[String: Any]], !tcs.isEmpty { delta["tool_calls"] = tcs }
                    if let fc = d["function_call"] as? [String: Any] {
                        let n = fc["name"] as? String ?? ""
                        let arg = fc["arguments"] as? String ?? ""
                        if !n.isEmpty || !arg.isEmpty { delta["function_call"] = fc }
                    }
                }
                nc["delta"] = delta
                if let fr = c["finish_reason"] as? String, !fr.isEmpty { nc["finish_reason"] = fr } else { nc["finish_reason"] = NSNull() }
                nchs.append(nc)
            }
            out["choices"] = nchs
        }
        if let u = obj["usage"] as? [String: Any] {
            var nu = u
            if nu["total_tokens"] == nil {
                let p = (nu["prompt_tokens"] as? Int) ?? ((nu["prompt_tokens"] as? NSNumber)?.intValue ?? 0)
                let cc = (nu["completion_tokens"] as? Int) ?? ((nu["completion_tokens"] as? NSNumber)?.intValue ?? 0)
                nu["total_tokens"] = p + cc
            }
            out["usage"] = nu
        } else {
            out["usage"] = NSNull()
        }
        return out
    }

    // MARK: - 凭证导入（login.sh 导出的 workbuddy-*.json，单个或数组）
    struct ImportedAccount {
        var uid: String
        var nickname: String
        var enterpriseId: String
        var accessToken: String
        var refreshToken: String
        var expiresAt: Double
        var domain: String
        var realmRaw: String
    }

    static func parseAuthJSON(_ text: String) -> [ImportedAccount] {
        guard let data = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) else { return [] }
        let list: [[String: Any]] = {
            if let arr = obj as? [[String: Any]] { return arr }
            if let one = obj as? [String: Any] { return [one] }
            return []
        }()
        var out: [ImportedAccount] = []
        for item in list {
            let account = item["account"] as? [String: Any] ?? [:]
            let auth = item["auth"] as? [String: Any] ?? [:]
            let at = auth["accessToken"] as? String ?? ""
            guard !at.isEmpty else { continue }
            out.append(ImportedAccount(
                uid: account["uid"] as? String ?? "",
                nickname: account["nickname"] as? String ?? "",
                enterpriseId: account["enterpriseId"] as? String ?? "",
                accessToken: at,
                refreshToken: auth["refreshToken"] as? String ?? "",
                expiresAt: (auth["expiresAt"] as? Double) ?? ((auth["expiresAt"] as? NSNumber)?.doubleValue ?? 0),
                domain: auth["domain"] as? String ?? "",
                realmRaw: auth["realm"] as? String ?? ""))
        }
        return out
    }
}

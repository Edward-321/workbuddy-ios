import Foundation

/// 上游账号池调度 + 转发。
/// workbuddy 的核心就是：把 OpenAI 兼容请求转给上游（网页端凭证），多账号轮询、熔断、重试。
final class UpstreamRouter {

    struct RouteResult {
        var status: Int
        var body: Data
        var model: String?
        var tokens: Int
    }

    /// 上游基址从 GatewayConfig.upstreamBase 读取（「我的 → 网关与密钥」设置）

    private var cursor = 0
    private var failureStreak: [UUID: Int] = [:]
    private var cooldownUntil: [UUID: Date] = [:]

    /// 从账号池挑选一个可用账号（轮询 + 冷却 + 熔断过滤）
    func pickAccount(_ accounts: [WbAccount], config: EgressConfig) -> WbAccount? {
        let now = Date()
        let usable = accounts.filter { acc in
            guard acc.enabled else { return false }
            if let cd = cooldownUntil[acc.id], cd > now { return false }
            if (failureStreak[acc.id] ?? 0) >= config.fuseThreshold { return false }
            return true
        }
        guard !usable.isEmpty else { return nil }
        cursor = (cursor + 1) % usable.count
        return usable[cursor]
    }

    func markFailure(_ id: UUID, config: EgressConfig) {
        let n = (failureStreak[id] ?? 0) + 1
        failureStreak[id] = n
        cooldownUntil[id] = Date().addingTimeInterval(TimeInterval(config.cooldownSeconds))
    }

    func markSuccess(_ id: UUID) {
        failureStreak[id] = 0
        cooldownUntil[id] = nil
    }

    static func resetAll() {
        // 供“熔断复位”按钮调用
    }

    // MARK: - 请求转发

    func forward(body: Data,
                 account: WbAccount,
                 config: EgressConfig,
                 upstreamBase: String,
                 completion: @escaping (RouteResult) -> Void) {

        var base = upstreamBase.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        let path = base.hasSuffix("/v1") ? "chat/completions" : "v1/chat/completions"
        guard !base.isEmpty, let url = URL(string: base + "/" + path) else {
            completion(RouteResult(status: 502,
                                   body: Self.errJSON("upstream not configured — 在「我的 → 网关与密钥」填写上游地址", code: "no_upstream"),
                                   model: nil, tokens: 0))
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(account.token)", forHTTPHeaderField: "Authorization")
        req.setValue("WorkBuddy-iOS/1.0", forHTTPHeaderField: "User-Agent")
        if config.stickySession {
            req.setValue(account.id.uuidString, forHTTPHeaderField: "X-Session-Id")
        }

        // 注入出站插件：system 提示词 / 温度 / 思考档位
        var payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        if config.temperature >= 0 { payload["temperature"] = config.temperature }
        if config.thinkBudget > 0 { payload["reasoning_effort"] = config.thinkBudget >= 2 ? "high" : "medium" }
        if !config.systemPrompt.isEmpty {
            var msgs = payload["messages"] as? [[String: Any]] ?? []
            msgs.insert(["role": "system", "content": config.systemPrompt], at: 0)
            payload["messages"] = msgs
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        URLSession.shared.dataTask(with: req) { data, resp, err in
            guard let http = resp as? HTTPURLResponse, let data else {
                completion(RouteResult(status: 502,
                                       body: Self.errJSON("upstream unreachable", code: "upstream_error"),
                                       model: nil, tokens: 0))
                return
            }
            var model: String?
            var tokens = 0
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                model = obj["model"] as? String
                if let usage = obj["usage"] as? [String: Any] {
                    tokens = (usage["total_tokens"] as? Int) ?? 0
                }
            }
            completion(RouteResult(status: http.statusCode, body: data, model: model, tokens: tokens))
        }.resume()
    }

    static func errJSON(_ message: String, code: String) -> Data {
        let obj: [String: Any] = ["error": ["message": message, "type": code]]
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
    }
}

import Foundation

struct SiteCheckinOutcome {
    var ok = false
    var already = false
    var message = ""
    var token: String? = nil
    var refresh: String? = nil
}

/// 第三方站点的真实签到接口：
/// - xingchi（星驰API公益站）:
///     GET/POST {base}/api/v1/user/checkin       Authorization: Bearer <网页 JWT>
///     POST     {base}/api/v1/auth/refresh       {"refresh_token":...} -> {access_token, refresh_token, expires_in}
/// - newapi（New API 系列，如 gemai.huchan.cn）:
///     POST {base}/api/user/checkin              Authorization: Bearer <会话 access_token>
///     POST {base}/api/user/auth/refresh         Cookie: <登录 cookie> -> {data:{access_token,...}}
final class SiteCheckinService {
    static let shared = SiteCheckinService()
    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 40
        cfg.httpShouldSetCookies = false
        session = URLSession(configuration: cfg)
    }

    private static let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"

    private func request(_ url: String, method: String = "GET",
                         headers: [String: String] = [:], json: [String: Any]? = nil)
        async -> (status: Int, obj: [String: Any], headers: [AnyHashable: Any]) {
        guard let u = URL(string: url) else { return (0, ["_err": "bad url"], [:]) }
        var req = URLRequest(url: u)
        req.httpMethod = method
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: json)
        } else if method == "POST" {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data("{}".utf8)
        }
        do {
            let (data, resp) = try await session.data(for: req)
            let http = resp as? HTTPURLResponse
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return (http?.statusCode ?? 0, obj, http?.allHeaderFields ?? [:])
        } catch {
            return (0, ["_err": error.localizedDescription], [:])
        }
    }

    private static func dataOf(_ obj: [String: Any]) -> [String: Any] {
        (obj["data"] as? [String: Any]) ?? obj
    }

    private static func msgOf(_ obj: [String: Any], fallback: String) -> String {
        if let m = obj["message"] as? String, !m.isEmpty { return m }
        if let m = obj["msg"] as? String, !m.isEmpty { return m }
        if let e = obj["_err"] as? String, !e.isEmpty { return e }
        return fallback
    }

    // MARK: - 入口
    func checkin(_ site: SiteCheckin) async -> SiteCheckinOutcome {
        if site.kind == "xingchi" { return await xingchi(site) }
        return await newapi(site)
    }

    // MARK: - 星驰（xingchiapi.com）
    private func xingchi(_ site: SiteCheckin) async -> SiteCheckinOutcome {
        var base = site.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        var token = site.token.trimmingCharacters(in: .whitespacesAndNewlines)
        var refresh = site.refresh.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = SiteCheckinOutcome()

        func doRefresh() async -> Bool {
            guard !refresh.isEmpty else { return false }
            let r = await request(base + "/api/v1/auth/refresh", method: "POST", json: ["refresh_token": refresh])
            guard r.status < 400,
                  let d = r.obj["data"] as? [String: Any],
                  let at = d["access_token"] as? String, !at.isEmpty else { return false }
            token = at
            out.token = at
            if let nr = d["refresh_token"] as? String, !nr.isEmpty {
                refresh = nr
                out.refresh = nr
            }
            return true
        }

        var r = await request(base + "/api/v1/user/checkin",
                              headers: ["Authorization": "Bearer " + token])
        if r.status == 401, await doRefresh() {
            r = await request(base + "/api/v1/user/checkin",
                              headers: ["Authorization": "Bearer " + token])
        }
        if r.status == 0 { out.message = "网络错误：" + Self.msgOf(r.obj, fallback: "连接失败"); return out }
        if r.status >= 400 { out.message = "失败：" + Self.msgOf(r.obj, fallback: "HTTP \(r.status)"); return out }

        let st = Self.dataOf(r.obj)
        if (st["enabled"] as? Bool) == false { out.message = "站点当前未开启签到活动"; return out }
        if (st["claimed_today"] as? Bool) == true {
            out.already = true
            let cnt = st["total_count"] ?? "-"
            out.message = "今天已签到（累计 \(cnt) 次）"
            return out
        }

        var p = await request(base + "/api/v1/user/checkin", method: "POST",
                              headers: ["Authorization": "Bearer " + token])
        if p.status == 401, await doRefresh() {
            p = await request(base + "/api/v1/user/checkin", method: "POST",
                              headers: ["Authorization": "Bearer " + token])
        }
        let reason = p.obj["reason"] as? String ?? ""
        if reason == "CHECKIN_ALREADY_CLAIMED" {
            out.already = true; out.message = "今天已经签过到了"; return out
        }
        if p.status == 0 { out.message = "网络错误：" + Self.msgOf(p.obj, fallback: "连接失败"); return out }
        let pd = Self.dataOf(p.obj)
        if p.status < 400 {
            let amt = pd["amount"].map { "\($0)" } ?? (st["amount"].map { "\($0)" } ?? "0")
            out.ok = true
            out.message = "签到成功，获得 \(amt) 额度"
            return out
        }
        out.message = "签到失败：" + Self.msgOf(p.obj, fallback: "HTTP \(p.status)")
        return out
    }

    // MARK: - New API 令牌续期（多形态尝试，兼容上游与二开站）
    /// refresh 可能是：Bearer 用 refresh token（rt 开头）、星驰式 {refresh_token}、或登录 Cookie 串
    func tryRefreshNewapi(base: String, refresh: String) async -> (token: String, refresh: String)? {
        guard !refresh.isEmpty else { return nil }
        // a) Bearer <refresh> 调上游 refresh 端点（二开站常见：refresh token 直接当凭证）
        if !refresh.contains("=") {
            let r = await request(base + "/api/user/auth/refresh", method: "POST",
                                  headers: ["Authorization": "Bearer " + refresh])
            if r.status < 400, let d = r.obj["data"] as? [String: Any],
               let at = d["access_token"] as? String, !at.isEmpty {
                let nr = d["refresh_token"] as? String ?? refresh
                return (at, nr)
            }
            // b) 星驰式 /api/v1/auth/refresh body
            let r2 = await request(base + "/api/v1/auth/refresh", method: "POST",
                                  json: ["refresh_token": refresh])
            if r2.status < 400, let d = r2.obj["data"] as? [String: Any],
               let at = d["access_token"] as? String, !at.isEmpty {
                let nr = d["refresh_token"] as? String ?? refresh
                return (at, nr)
            }
        }
        // c) Cookie 式（上游 new-api 形态）
        if refresh.contains("=") {
            let r = await request(base + "/api/user/auth/refresh", method: "POST",
                                  headers: ["Cookie": refresh])
            if r.status < 400, (r.obj["success"] as? Bool) == true,
               let d = r.obj["data"] as? [String: Any],
               let at = d["access_token"] as? String, !at.isEmpty {
                var cookie = refresh
                if let hdr = r.headers as? [String: String], let u = URL(string: base) {
                    let cs = HTTPCookie.cookies(withResponseHeaderFields: hdr, for: u)
                    if !cs.isEmpty, let m = Self.merge(cookie: refresh, with: cs) { cookie = m }
                }
                return (at, cookie)
            }
        }
        return nil
    }

    // MARK: - New API（gemai.huchan.cn 等）
    private func newapi(_ site: SiteCheckin) async -> SiteCheckinOutcome {
        var base = site.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        var token = site.token.trimmingCharacters(in: .whitespacesAndNewlines)
        var cookie = site.refresh.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = SiteCheckinOutcome()

        func doRefresh() async -> Bool {
            guard !cookie.isEmpty else { return false }
            if let (at, nr) = await Self.shared.tryRefreshNewapi(base: base, refresh: cookie) {
                token = at
                cookie = nr
                out.token = at
                out.refresh = nr
                return true
            }
            return false
        }

        if token.isEmpty {
            if await doRefresh() == false {
                out.message = "未配置令牌：请先在 App 内「网页登录」获取"
                return out
            }
        }

        var r = await request(base + "/api/user/checkin", method: "POST",
                              headers: ["Authorization": "Bearer " + token])
        if r.status == 401, await doRefresh() {
            r = await request(base + "/api/user/checkin", method: "POST",
                              headers: ["Authorization": "Bearer " + token])
        }
        if r.status == 0 { out.message = "网络错误：" + Self.msgOf(r.obj, fallback: "连接失败"); return out }
        if (r.obj["success"] as? Bool) == true {
            let d = r.obj["data"] as? [String: Any] ?? [:]
            let awarded = d["quota_awarded"].map { "\($0)" } ?? "?"
            out.ok = true
            out.message = "签到成功，获得 \(awarded) 额度"
            return out
        }
        let msg = Self.msgOf(r.obj, fallback: "HTTP \(r.status)")
        let lower = msg.lowercased()
        if lower.contains("already") || msg.contains("已签到") || msg.contains("已签到过") || msg.contains("已经签到") {
            out.already = true
            out.message = "今天已签到"
            return out
        }
        out.message = "签到失败：\(msg)"
        return out
    }

    static func merge(cookie: String, with fresh: [HTTPCookie]) -> String? {
        var map: [String: String] = [:]
        for part in cookie.split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces)
            if let eq = kv.firstIndex(of: "=") {
                map[String(kv[..<eq])] = String(kv[kv.index(after: eq)...])
            }
        }
        for c in fresh { map[c.name] = c.value }
        if map.isEmpty { return nil }
        return map.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }
}

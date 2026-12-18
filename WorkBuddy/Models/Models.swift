import Foundation
import Combine

// MARK: - 账号模型（对应 workbuddy 账号池）
struct WbAccount: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var alias: String                  // 备注名，例如 "国内-1"
    var phone: String
    var token: String                  // accessToken
    var refreshToken: String = ""
    var uid: String = ""               // workbuddy uid（真实账号导入后有值）
    var enterpriseId: String = ""
    var domain: String = ""
    var realm: String = ""             // "" / "cn" / "global"
    var expiresAt: Double = 0          // accessToken 过期时刻（epoch 秒）
    var region: AccountRegion = .domestic
    var enabled: Bool = true
    var credits: Int = 0               // 剩余积分
    var lastSign: Date?
    var state: AccountState = .unknown

    enum AccountRegion: String, Codable, CaseIterable {
        case domestic = "国内"
        case overseas = "国际"
    }

    enum AccountState: String, Codable {
        case ready = "就绪"
        case signing = "签到中"
        case expired = "凭证失效"
        case unknown = "未知"
    }

    init(alias: String, phone: String, token: String = "",
         refreshToken: String = "", uid: String = "", enterpriseId: String = "",
         domain: String = "", realm: String = "", expiresAt: Double = 0,
         region: AccountRegion = .domestic, credits: Int = 0,
         enabled: Bool = true, state: AccountState = .unknown) {
        self.alias = alias
        self.phone = phone
        self.token = token
        self.refreshToken = refreshToken
        self.uid = uid
        self.enterpriseId = enterpriseId
        self.domain = domain
        self.realm = realm
        self.expiresAt = expiresAt
        self.region = region
        self.credits = credits
        self.enabled = enabled
        self.state = state
    }

    // MARK: Codable（旧持久化数据缺新字段时按默认值解码，不丢数据）
    private enum CodingKeys: String, CodingKey {
        case id, alias, phone, token, refreshToken, uid, enterpriseId, domain, realm
        case expiresAt, region, enabled, credits, lastSign, state
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        alias = try c.decodeIfPresent(String.self, forKey: .alias) ?? ""
        phone = try c.decodeIfPresent(String.self, forKey: .phone) ?? ""
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        refreshToken = try c.decodeIfPresent(String.self, forKey: .refreshToken) ?? ""
        uid = try c.decodeIfPresent(String.self, forKey: .uid) ?? ""
        enterpriseId = try c.decodeIfPresent(String.self, forKey: .enterpriseId) ?? ""
        domain = try c.decodeIfPresent(String.self, forKey: .domain) ?? ""
        realm = try c.decodeIfPresent(String.self, forKey: .realm) ?? ""
        expiresAt = try c.decodeIfPresent(Double.self, forKey: .expiresAt) ?? 0
        region = try c.decodeIfPresent(AccountRegion.self, forKey: .region) ?? .domestic
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        credits = try c.decodeIfPresent(Int.self, forKey: .credits) ?? 0
        lastSign = try c.decodeIfPresent(Date.self, forKey: .lastSign)
        state = try c.decodeIfPresent(AccountState.self, forKey: .state) ?? .unknown
    }
}

// MARK: - 模型条目（从本地目录 / 上游拉取后缓存）
struct WbModel: Identifiable, Codable, Hashable {
    var id: String            // 即 model 名，例如 deepseek-v4.1-flash
    var owner: String = "local"
    var created: Int = 0
    var isLocal: Bool = true
}

// MARK: - 日志
struct WbLog: Identifiable, Codable {
    var id: UUID = UUID()
    var time: Date = Date()
    var level: LogLevel = .info
    var text: String

    enum LogLevel: String, Codable {
        case info, warn, error, auto
        var tag: String {
            switch self {
            case .info: return ""
            case .warn: return "[警告] "
            case .error: return "[错误] "
            case .auto: return "[自动] "
            }
        }
    }
}

// MARK: - Token 用量
struct WbUsage: Codable {
    var todayRequests: Int = 0
    var todayTokens: Int = 0
    var lastModel: String = "-"
    var totalRequests: Int = 0
    var failures: Int = 0
}

// MARK: - 出站与限流配置
struct EgressConfig: Codable {
    var temperature: Double = 0.7
    var cooldownSeconds: Int = 3          // 账号轮询冷却
    var fuseThreshold: Int = 5            // 熔断阈值（连续失败次数）
    var stickySession: Bool = true        // 会话粘性
    var thinkBudget: Int = 0              // 思考档位 0=关闭
    var systemPrompt: String = ""
    var maxRetries: Int = 2
}

// MARK: - 全局网关配置
struct GatewayConfig: Codable {
    var port: Int = 8788
    var apiKey: String = "sk-workbuddy-local"
    var upstreamBase: String = ""            // OpenAI 兼容上游，如 https://host/v1；留空则转发返回 502
    var allowLAN: Bool = false            // 是否绑定 0.0.0.0
    var autoStartOnLaunch: Bool = true
    var noTraceLogin: Bool = true         // 无痕登录
    var keepAlive: Bool = true            // 账号保活
    var logRetentionDays: Int = 7
    var directMode: Bool = false          // 直连 WorkBuddy 上游（不需要上游地址；SSE 透传）
    var autoSignIn: Bool = false          // 每天定时自动签到（真实接口）
    var autoSignInHour: Int = 8           // 自动签到执行时间（0-23 时）

    init() {}

    private enum CodingKeys: String, CodingKey {
        case port, apiKey, upstreamBase, allowLAN, autoStartOnLaunch, noTraceLogin, keepAlive, logRetentionDays
        case directMode, autoSignIn, autoSignInHour
    }

    /// 自定义解码：新字段缺省按默认值处理，旧版持久化数据不丢账号
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 8788
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? "sk-workbuddy-local"
        upstreamBase = try c.decodeIfPresent(String.self, forKey: .upstreamBase) ?? ""
        allowLAN = try c.decodeIfPresent(Bool.self, forKey: .allowLAN) ?? false
        autoStartOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .autoStartOnLaunch) ?? true
        noTraceLogin = try c.decodeIfPresent(Bool.self, forKey: .noTraceLogin) ?? true
        keepAlive = try c.decodeIfPresent(Bool.self, forKey: .keepAlive) ?? true
        logRetentionDays = try c.decodeIfPresent(Int.self, forKey: .logRetentionDays) ?? 7
        directMode = try c.decodeIfPresent(Bool.self, forKey: .directMode) ?? false
        autoSignIn = try c.decodeIfPresent(Bool.self, forKey: .autoSignIn) ?? false
        autoSignInHour = try c.decodeIfPresent(Int.self, forKey: .autoSignInHour) ?? 8
    }
}

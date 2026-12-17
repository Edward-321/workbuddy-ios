import Foundation
import Combine

// MARK: - 账号模型（对应 workbuddy 账号池）
struct WbAccount: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var alias: String                  // 备注名，例如 "国内-1"
    var phone: String
    var token: String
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
}

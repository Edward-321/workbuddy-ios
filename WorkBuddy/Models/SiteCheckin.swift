import Foundation

/// 第三方 API 站的每日签到配置（星驰 / New API 站）。
struct SiteCheckin: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var kind: String                  // "xingchi" | "newapi"
    var name: String
    var baseURL: String
    var token: String = ""            // xingchi: 网页 access_token(JWT); newapi: Bearer access_token
    var refresh: String = ""          // xingchi: refresh_token; newapi: 登录 Cookie 串
    var enabled: Bool = true
    var lastDay: String = ""          // yyyy-MM-dd（北京时间）
    var lastStatus: String = ""
    var lastCheck: Date?
    var detail: String = ""

    static func presets() -> [SiteCheckin] {
        [
            SiteCheckin(kind: "xingchi", name: "星驰API公益站", baseURL: "https://xingchiapi.com",
                        detail: "xingchiapi.com · 每日签到领 300 额度"),
            SiteCheckin(kind: "newapi", name: "哈基米API站", baseURL: "https://gemai.huchan.cn",
                        detail: "gemai.huchan.cn · New API 每日签到（随机额度）")
        ]
    }
}

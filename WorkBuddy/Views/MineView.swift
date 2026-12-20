import SwiftUI

struct MineView: View {
    @EnvironmentObject var store: AppStore
    @State private var showGateway = false
    @State private var noTrace = true
    @State private var showEgress = false
    @State private var showVersion = false

    var body: some View {
        VStack(spacing: 0) {
            WBNavBar(title: "我的", subtitle: "功能与设置") {
                AnyView(StatusPill(running: store.isRunning))
            }

            ScrollView {
                VStack(spacing: 0) {
                    WBCard(padding: 0) {
                        VStack(spacing: 0) {
                            SettingRow(icon: "cylinder.fill", title: "网关与密钥",
                                       subtitle: "\(store.isRunning ? "运行中" : "已停止") · 地址、启停与 API Key 都在这里",
                                       action: { showGateway = true })
                            WBDivider().padding(.leading, 58)
                            SettingRow(icon: "checkmark.square", title: "任务中心",
                                       subtitle: "成长任务与夜猫子，全部账号一键跑",
                                       action: { store.signAllAccounts() })
                            WBDivider().padding(.leading, 58)
                            SettingRow(icon: "house.fill", title: "用量统计",
                                       subtitle: "请求、Tokens、趋势与失败原因",
                                       action: {})
                            WBDivider().padding(.leading, 58)
                            SettingRow(icon: "clock", title: "自动化任务",
                                       subtitle: "签到、活跃、旅行、夜猫子的时点与立即执行",
                                       action: { store.refreshCredentials() })
                        }
                    }
                    .padding(.horizontal, 14)

                    SectionLabel(text: "设置")

                    WBCard(padding: 0) {
                        VStack(spacing: 0) {
                            SettingRow(icon: "shield.lefthalf.filled", title: "无痕登录",
                                       subtitle: "每次打开登录窗口先清空上次缓存，可连续登录多个账号；关闭则复用会话",
                                       showToggle: true,
                                       toggleOn: Binding(get: { store.gateway.noTraceLogin },
                                                         set: { store.gateway.noTraceLogin = $0 }))
                            WBDivider().padding(.leading, 58)
                            SettingRow(icon: "shield.checkerboard", title: "账号保活",
                                       subtitle: "已开启 · 点击设置自检、厂商放行与悬浮球",
                                       action: {})
                            WBDivider().padding(.leading, 58)
                            SettingRow(icon: "checkmark.seal", title: "自动签到",
                                       subtitle: "每天 \(String(format: "%02d", store.gateway.autoSignInHour)):00 自动签到：WorkBuddy 账号 + 已启用的第三方站点（星驰/哈基米）",
                                       showToggle: true,
                                       toggleOn: Binding(get: { store.gateway.autoSignIn },
                                                         set: { store.gateway.autoSignIn = $0; store.updateAutoSignSchedule() }))
                            WBDivider().padding(.leading, 58)
                            SettingRow(icon: "bolt.horizontal.circle", title: "直连 WorkBuddy",
                                       subtitle: "直连模式：chat 请求直接打 WorkBuddy 官方接口，不需要上游地址",
                                       showToggle: true,
                                       toggleOn: Binding(get: { store.gateway.directMode },
                                                         set: { store.gateway.directMode = $0 }))
                            WBDivider().padding(.leading, 58)
                            SettingRow(icon: "slider.horizontal.3", title: "出站与限流",
                                       subtitle: "提示词、思考档位、冷却、熔断、会话粘性",
                                       action: { showEgress = true })
                            WBDivider().padding(.leading, 58)
                            SettingRow(icon: "clock.arrow.circlepath", title: "数据管理",
                                       subtitle: "日志保留、存储占用和清理",
                                       action: { store.logs.removeAll() })
                        }
                    }
                    .padding(.horizontal, 14)

                    SectionLabel(text: "关于")

                    WBCard(padding: 0) {
                        VStack(spacing: 0) {
                            SettingRow(icon: "info", title: "当前版本",
                                       subtitle: "v1.6.0 · 11128绕过 · 站点多账号 · 直连",
                                       action: { showVersion = true })
                            WBDivider().padding(.leading, 58)
                            SettingRow(icon: "text.bubble", title: "交流群",
                                       subtitle: "QQ 群 1129749044 · 点按直接跳加群卡片",
                                       action: {})
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 30)
                }
            }
            .background(Color.wbPageBg)
        }
        .background(Color.wbPageBg)
        .sheet(isPresented: $showGateway) { GatewaySheet() }
        .sheet(isPresented: $showEgress) { EgressSheet() }
    }
}

// MARK: - 网关与密钥
struct GatewaySheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("监听") {
                    HStack {
                        Text("端口")
                        Spacer()
                        TextField("8788", value: $store.gateway.port, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                    Toggle("允许局域网访问", isOn: $store.gateway.allowLAN)
                    Toggle("启动 App 时自动起服务", isOn: $store.gateway.autoStartOnLaunch)
                }
                Section("API Key") {
                    TextField("sk-...", text: $store.gateway.apiKey)
                        .font(.system(.body, design: .monospaced))
                    Text("客户端请求头需带：Authorization: Bearer \(store.gateway.apiKey)")
                        .font(.caption).foregroundColor(.secondary)
                }
                Section("上游地址") {
                    TextField("https://your-gateway.example.com/v1", text: $store.gateway.upstreamBase)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                    Text("账号池把请求转发到 上游 /v1/chat/completions（OpenAI 兼容；留空则转发返回 502）")
                        .font(.caption).foregroundColor(.secondary)
                    Toggle("直连 WorkBuddy（不需要上游地址）", isOn: $store.gateway.directMode)
                    Text("直连模式：用账号池凭证直接请求 WorkBuddy 官方 /v2/chat/completions，SSE 流式透传；关闭则走上面的上游地址")
                        .font(.caption).foregroundColor(.secondary)
                }
                Section("自动签到") {
                    Toggle("开启自动签到（真实接口）", isOn: Binding(
                        get: { store.gateway.autoSignIn },
                        set: { store.gateway.autoSignIn = $0; store.updateAutoSignSchedule() }))
                    Stepper("每天执行时间：\(String(format: "%02d", store.gateway.autoSignInHour)):00",
                            value: $store.gateway.autoSignInHour, in: 0...23)
                    Text("开启后：每天到点自动签到全部启用账号（WorkBuddy 真实接口）并同步余额，同时给已启用的第三方站点（星驰/哈基米）签到；App 在前台或巨魔后台保活时生效，同日不重复")
                        .font(.caption).foregroundColor(.secondary)
                }
                Section("地址") {
                    LabeledContent("本机", value: store.localBase)
                    LabeledContent("局域网", value: store.lanBase)
                }
                Section {
                    Button(store.isRunning ? "停止服务" : "启动服务") {
                        store.toggleGateway()
                    }
                }
            }
            .navigationTitle("网关与密钥")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

// MARK: - 出站与限流
struct EgressSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("出站") {
                    VStack(alignment: .leading) {
                        Text("温度 \(store.egress.temperature, specifier: "%.1f")")
                        Slider(value: $store.egress.temperature, in: 0...2, step: 0.1)
                    }
                    Stepper("思考档位：\(store.egress.thinkBudget)", value: $store.egress.thinkBudget, in: 0...3)
                }
                Section("限流") {
                    Stepper("账号冷却：\(store.egress.cooldownSeconds)s", value: $store.egress.cooldownSeconds, in: 0...60)
                    Stepper("熔断阈值：\(store.egress.fuseThreshold) 次", value: $store.egress.fuseThreshold, in: 1...20)
                    Stepper("最大重试：\(store.egress.maxRetries)", value: $store.egress.maxRetries, in: 0...5)
                    Toggle("会话粘性", isOn: $store.egress.stickySession)
                }
                Section("提示词注入") {
                    TextEditor(text: $store.egress.systemPrompt)
                        .frame(minHeight: 80)
                        .font(.system(size: 13))
                }
            }
            .navigationTitle("出站与限流")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

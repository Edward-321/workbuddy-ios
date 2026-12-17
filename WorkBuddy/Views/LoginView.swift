import SwiftUI
import UIKit

/// WorkBuddy OAuth 设备授权登录：
/// 1. App 调 /v2/plugin/auth/state?platform=CLI 拿授权链接
/// 2. 用户在浏览器（或微信）打开链接完成登录
/// 3. App 每 4 秒轮询 /v2/plugin/auth/token?state=，成功即取账号信息入池
struct LoginView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss

    @State private var realmGlobal = false
    @State private var authUrl: String?
    @State private var polling = false
    @State private var statusText = "选择版本后点「发起登录」"
    @State private var loginTask: Task<Void, Never>?
    @State private var gotIt = false

    var body: some View {
        NavigationStack {
            Form {
                Section("登录版本") {
                    Picker("版本", selection: $realmGlobal) {
                        Text("国内版 · copilot.tencent.com").tag(false)
                        Text("国际版 · workbuddy.ai").tag(true)
                    }
                    .pickerStyle(.inline)
                    .disabled(polling)
                }

                if let url = authUrl {
                    Section("授权链接") {
                        Text(url)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        Button {
                            UIPasteboard.general.string = url
                            statusText = "链接已复制：去浏览器粘贴打开并完成登录，这里会自动检测"
                        } label: {
                            Label("复制链接", systemImage: "doc.on.doc")
                        }
                        if let u = URL(string: url) {
                            Link(destination: u) {
                                Label("在浏览器打开", systemImage: "safari")
                            }
                        }
                    }
                }

                Section {
                    if polling {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(statusText).font(.caption).foregroundColor(.secondary)
                        }
                    } else {
                        Text(statusText).font(.caption).foregroundColor(.secondary)
                    }
                    Button {
                        startLogin()
                    } label: {
                        Label(authUrl == nil ? "发起登录" : "重新发起",
                              systemImage: "person.badge.key")
                    }
                    .disabled(polling)
                    if polling {
                        Button(role: .destructive) {
                            cancelPoll()
                        } label: {
                            Label("取消轮询", systemImage: "stop.circle")
                        }
                    }
                } footer: {
                    Text("设备授权流程：App 申请授权链接 → 你在浏览器里完成登录（扫码/账密均可）→ App 自动检测登录态、导入账号并同步积分。凭证只存在本机。")
                }
            }
            .navigationTitle("登录 WorkBuddy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        cancelPoll()
                        dismiss()
                    }
                }
            }
            .onDisappear { loginTask?.cancel() }
        }
    }

    private func startLogin() {
        let realm: WBRealm = realmGlobal ? .global : .cn
        polling = true
        gotIt = false
        statusText = "正在申请授权链接…"
        loginTask = Task { @MainActor in
            defer { polling = false }
            guard let s = await WorkBuddyAPI.shared.authState(realm) else {
                statusText = "申请授权链接失败（网络或风控），稍后重试"
                return
            }
            authUrl = s.authUrl
            statusText = "等待登录…（每 4 秒自动检测，最长 6 分钟）"
            for _ in 0..<90 {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if Task.isCancelled { return }
                if let tok = await WorkBuddyAPI.shared.pollToken(realm, state: s.state) {
                    let acct = await WorkBuddyAPI.shared.loginAccount(
                        realm, state: s.state, accessToken: tok.accessToken)
                    store.addLoggedInAccount(token: tok,
                                             uid: acct.uid,
                                             enterpriseId: acct.enterpriseId,
                                             nickname: acct.nickname,
                                             realmRaw: realmGlobal ? "global" : "cn")
                    gotIt = true
                    let name = acct.nickname.isEmpty ? acct.uid : acct.nickname
                    statusText = "登录成功：\(name) 已入池，正在签到并同步余额…"
                    if !acct.uid.isEmpty {
                        store.checkinAccount(uid: acct.uid)
                    }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    dismiss()
                    return
                }
            }
            statusText = "超时：未检测到登录完成（可重新发起）"
        }
    }

    private func cancelPoll() {
        loginTask?.cancel()
        polling = false
        statusText = "已取消"
    }
}

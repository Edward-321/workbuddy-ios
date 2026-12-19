import SwiftUI

// MARK: - 账号
struct AccountsView: View {
    @EnvironmentObject var store: AppStore
    @State private var showImport = false
    @State private var showLogin = false
    @State private var showSites = false

    var body: some View {
        VStack(spacing: 0) {
            WBNavBar(title: "账号", subtitle: "账号池管理") {
                AnyView(StatusPill(running: store.isRunning))
            }
            List {
                Section {
                    Button {
                        showLogin = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "person.badge.key.fill")
                                .foregroundColor(.white)
                                .frame(width: 28, height: 28)
                                .background(Color.wbBlue)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("登录 WorkBuddy 账号")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(.wbTextMain)
                                Text("App 内发起授权，浏览器完成登录后自动入池")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.wbTextSub)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                } header: {
                    Text("真实登录")
                }

                Section {
                    Button {
                        showSites = true
                    } label: {
                        Label("其他站点签到（星驰 / 哈基米）", systemImage: "globe.asia.australia.fill")
                    }
                } header: {
                    Text("第三方站点")
                }

                Section {
                    ForEach($store.accounts) { $acc in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(acc.alias).font(.system(size: 15, weight: .medium))
                                Spacer()
                                Text(acc.state.rawValue)
                                    .font(.system(size: 11))
                                    .foregroundColor(stateColor(acc.state))
                            }
                            Text(acc.uid.isEmpty
                                 ? "\(acc.phone) · \(acc.region.rawValue) · 积分 \(acc.credits)"
                                 : "\(acc.uid) · \(acc.region.rawValue) · 积分 \(acc.credits)")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(.secondary)
                            if let t = acc.lastSign {
                                Text("上次签到 \(HomeView.fmt(t))").font(.system(size: 11)).foregroundColor(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                        .swipeActions {
                            Button(role: .destructive) {
                                store.accounts.removeAll { $0.id == acc.id }
                            } label: { Label("删除", systemImage: "trash") }
                            Button {
                                acc.enabled.toggle()
                            } label: { Label(acc.enabled ? "禁用" : "启用", systemImage: "power") }
                            .tint(.orange)
                        }
                    }
                } header: { Text("共 \(store.accounts.count) 个") }

                Section {
                    Button {
                        showImport = true
                    } label: { Label("导入凭证 JSON（workbuddy-*.json）", systemImage: "square.and.arrow.down") }

                    Button {
                        store.signAllAccounts()
                    } label: { Label("全部一键签到", systemImage: "checkmark.seal.fill") }

                    Button {
                        store.refreshBalances()
                    } label: { Label("刷新全部余额", systemImage: "creditcard.fill") }

                    Button {
                        store.refreshCredentials()
                    } label: { Label("刷新全部凭证", systemImage: "arrow.triangle.2.circlepath") }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.wbPageBg)
        }
        .background(Color.wbPageBg)
        .sheet(isPresented: $showImport) { ImportSheet() }
        .sheet(isPresented: $showLogin) { LoginView() }
        .sheet(isPresented: $showSites) { SitesView().environmentObject(store) }
    }

    private func stateColor(_ s: WbAccount.AccountState) -> Color {
        switch s {
        case .ready: return .wbGreen
        case .signing: return .wbBlue
        case .expired: return .red
        case .unknown: return .secondary
        }
    }
}

// MARK: - 凭证导入
struct ImportSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss
    @State private var text = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                TextEditor(text: $text)
                    .font(.system(.body, design: .monospaced))
                    .frame(maxHeight: .infinity)
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                Text("支持 login.sh 导出的 workbuddy-*.json：单个对象或数组\n格式 {\"account\":{\"uid\",…},\"auth\":{\"accessToken\",\"refreshToken\",…}}")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.bottom, 8)
            }
            .navigationTitle("导入凭证 JSON")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        _ = store.importCredentials(text)
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - 模型
struct ModelsView: View {
    @EnvironmentObject var store: AppStore
    @State private var newModel = ""

    var body: some View {
        VStack(spacing: 0) {
            WBNavBar(title: "模型", subtitle: "本地模型目录") {
                AnyView(StatusPill(running: store.isRunning))
            }
            List {
                Section {
                    ForEach(store.models) { m in
                        HStack {
                            Image(systemName: "cpu").foregroundColor(.wbBlue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.id).font(.system(size: 14, design: .monospaced))
                                Text(m.owner).font(.system(size: 11)).foregroundColor(.secondary)
                            }
                        }
                    }
                    .onDelete { idx in
                        store.models.remove(atOffsets: idx)
                    }
                } header: { Text("\(store.models.count) 个模型") }

                Section("添加模型名") {
                    HStack {
                        TextField("deepseek-v4.1-flash", text: $newModel)
                            .font(.system(size: 14, design: .monospaced))
                            .autocapitalization(.none)
                        Button("添加") {
                            let n = newModel.trimmingCharacters(in: .whitespaces)
                            guard !n.isEmpty, !store.models.contains(where: { $0.id == n }) else { return }
                            store.models.append(WbModel(id: n))
                            newModel = ""
                        }
                    }
                    Button("从上游同步 /v1/models") {
                        // 真实实现：拉取上游模型列表并合并
                        store.appendLog("已触发模型目录同步", level: .auto)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.wbPageBg)
        }
        .background(Color.wbPageBg)
    }
}

// MARK: - 记录
struct LogsView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        VStack(spacing: 0) {
            WBNavBar(title: "记录", subtitle: "操作日志") {
                AnyView(
                    Button {
                        store.logs.removeAll()
                    } label: {
                        Text("清空").font(.system(size: 13)).foregroundColor(.wbBlue)
                    }
                )
            }
            List {
                ForEach(store.logs) { log in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(HomeView.fmt(log.time))
                            .font(.system(size: 11)).foregroundColor(.secondary)
                        Text(log.level.tag + log.text)
                            .font(.system(size: 13))
                    }
                    .padding(.vertical, 2)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.wbPageBg)
        }
        .background(Color.wbPageBg)
    }
}

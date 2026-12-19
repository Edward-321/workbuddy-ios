import SwiftUI
import WebKit

/// 其他站点签到页：星驰API公益站 + 哈基米API站（New API）
struct SitesView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss
    @State private var loginSite: SiteCheckin?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach($store.sites) { $site in
                        SiteCard(site: $site,
                                 onLogin: { loginSite = site },
                                 onCheckin: { store.siteCheckinNow(id: site.id) })
                    }
                } footer: {
                    Text("「自动签到」开关打开后，这两个站点也会每天随 WorkBuddy 账号一起自动签到。令牌获取：点「网页登录获取令牌」→ 在弹出的网页里登录一次即可自动抓取。")
                }
                Section {
                    Button {
                        store.siteCheckinAll()
                    } label: {
                        Label("全部站点立即签到", systemImage: "checkmark.seal.fill")
                    }
                }
            }
            .navigationTitle("其他站点签到")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { store.persistSites(); dismiss() }
                }
            }
            .sheet(item: $loginSite) { site in
                NavigationStack {
                    SiteWebLogin(kind: site.kind, baseURL: site.baseURL) { token, refresh in
                        store.updateSiteTokens(id: site.id, token: token, refresh: refresh)
                        loginSite = nil
                    }
                    .navigationTitle("登录 \(site.name)")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { loginSite = nil }
                        }
                    }
                }
            }
        }
        .onDisappear { store.persistSites() }
    }
}

struct SiteCard: View {
    @Binding var site: SiteCheckin
    var onLogin: () -> Void
    var onCheckin: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(site.name).font(.system(size: 15, weight: .semibold))
                Spacer()
                Toggle("", isOn: $site.enabled).labelsHidden()
            }
            Text(site.detail).font(.caption).foregroundColor(.secondary)
            TextField("access_token / Bearer token", text: $site.token)
                .font(.system(.caption, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("refresh_token / Cookie（自动续期用，可留空）", text: $site.refresh)
                .font(.system(.caption, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            HStack(spacing: 10) {
                Button {
                    onLogin()
                } label: {
                    Label("网页登录获取令牌", systemImage: "safari")
                }
                .buttonStyle(.bordered)

                Button {
                    onCheckin()
                } label: {
                    Label("立即签到", systemImage: "checkmark.circle")
                }
                .buttonStyle(.borderedProminent)
            }
            .font(.caption)
            if !site.lastStatus.isEmpty {
                Text(site.lastStatus)
                    .font(.caption)
                    .foregroundColor(site.lastStatus.contains("成功") ? .wbGreen : .secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - App 内网页登录（登录后自动抓取令牌）
struct SiteWebLogin: UIViewRepresentable {
    let kind: String
    let baseURL: String
    let onTokens: (String, String) -> Void

    func makeCoordinator() -> Coord { Coord(self) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        context.coordinator.webView = wv
        if let u = URL(string: baseURL) { wv.load(URLRequest(url: u)) }
        context.coordinator.startPolling()
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coord: NSObject, WKNavigationDelegate {
        var parent: SiteWebLogin
        weak var webView: WKWebView?
        private var timer: Timer?
        private var done = false

        init(_ p: SiteWebLogin) { parent = p }

        func startPolling() {
            timer?.invalidate()
            let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
                self?.extract()
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        deinit { timer?.invalidate() }

        private func finish(token: String, refresh: String) {
            guard !done else { return }
            done = true
            timer?.invalidate()
            DispatchQueue.main.async { self.parent.onTokens(token, refresh) }
        }

        private func extract() {
            guard !done, let wv = webView else { return }
            if parent.kind == "xingchi" {
                let js = "(function(){try{return JSON.stringify({a:localStorage.getItem('auth_token')||'',r:localStorage.getItem('refresh_token')||''});}catch(e){return '';}})()"
                wv.evaluateJavaScript(js) { [weak self] res, _ in
                    guard let self, !self.done else { return }
                    if let s = res as? String, let d = s.data(using: .utf8),
                       let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                       let a = o["a"] as? String, !a.isEmpty {
                        let r = o["r"] as? String ?? ""
                        self.finish(token: a, refresh: r)
                    }
                }
            } else {
                let js = "return await (async () => { try { const r = await fetch('/api/user/auth/refresh', {method:'POST', credentials:'include', headers:{'Content-Type':'application/json'}}); const j = await r.json(); return JSON.stringify(j); } catch(e) { return ''; } })();"
                wv.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { [weak self] result in
                    guard let self, !self.done else { return }
                    if case .success(let val) = result, let s = val as? String, let d = s.data(using: .utf8),
                       let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                       (o["success"] as? Bool) == true,
                       let dd = o["data"] as? [String: Any],
                       let at = dd["access_token"] as? String, !at.isEmpty {
                        wv.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                            let cookie = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                            self.finish(token: at, refresh: cookie)
                        }
                    }
                }
            }
        }
    }
}

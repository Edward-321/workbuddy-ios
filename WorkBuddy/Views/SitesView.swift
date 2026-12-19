import SwiftUI
import WebKit

/// 其他站点签到页：星驰API公益站 + 哈基米API站（New API）。支持同站多账号。
struct SitesView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss
    @State private var loginSite: SiteCheckin?
    @State private var showAddSheet = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach($store.sites) { $site in
                        SiteCard(site: $site,
                                 onLogin: { loginSite = site },
                                 onCheckin: { store.siteCheckinNow(id: site.id) })
                    }
                    .onDelete { idx in
                        store.sites.remove(atOffsets: idx)
                        store.persistSites()
                    }
                } header: {
                    Text("账号列表（左滑删除）")
                } footer: {
                    Text("每个条目 = 一个账号。同站多号：点下方「添加账号」再登录一次即可（每次登录独立会话，互不覆盖）。「自动签到」开启后全部已启用条目每天一起签。")
                }
                Section {
                    Button {
                        showAddSheet = true
                    } label: {
                        Label("添加账号（支持同站多号）", systemImage: "plus.circle.fill")
                    }
                    Button {
                        store.siteCheckinAll()
                    } label: {
                        Label("全部立即签到", systemImage: "checkmark.seal.fill")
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
                SiteLoginSheet(site: site) { token, refresh in
                    store.updateSiteTokens(id: site.id, token: token, refresh: refresh)
                    loginSite = nil
                }
            }
            .confirmationDialog("选择站点", isPresented: $showAddSheet, titleVisibility: .visible) {
                Button("星驰API公益站（xingchiapi.com）") {
                    store.addSite(kind: "xingchi", name: "星驰API公益站", baseURL: "https://xingchiapi.com")
                }
                Button("哈基米API站（gemai.huchan.cn）") {
                    store.addSite(kind: "newapi", name: "哈基米API站", baseURL: "https://gemai.huchan.cn")
                }
            }
        }
        .onDisappear { store.persistSites() }
    }
}

// MARK: - 登录容器（网页 + 手动抓取按钮）
struct SiteLoginSheet: View {
    let site: SiteCheckin
    let onTokens: (String, String) -> Void
    @State private var grabTick = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SiteWebLogin(kind: site.kind, baseURL: site.baseURL,
                         grabTick: grabTick) { token, refresh in
                onTokens(token, refresh)
            }
            .navigationTitle("登录 \(site.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("我已登录，抓取") { grabTick += 1 }
                }
            }
        }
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
            Text(site.baseURL).font(.caption2).foregroundColor(.secondary)
            HStack(spacing: 10) {
                Button {
                    onLogin()
                } label: {
                    Label(site.token.isEmpty ? "网页登录获取令牌" : "重新登录", systemImage: "safari")
                }
                .buttonStyle(.bordered)

                Button {
                    onCheckin()
                } label: {
                    Label("立即签到", systemImage: "checkmark.circle")
                }
                .buttonStyle(.borderedProminent)
                .disabled(site.token.isEmpty && site.refresh.isEmpty)
            }
            .font(.caption)
            if !site.token.isEmpty {
                Text("令牌：\(site.token.prefix(18))…")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if !site.lastStatus.isEmpty {
                Text(site.lastStatus)
                    .font(.caption)
                    .foregroundColor(site.lastStatus.contains("成功") || site.lastStatus.contains("已签") ? .wbGreen : .secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - App 内网页登录（登录后自动抓取令牌；独立会话支持多账号）
struct SiteWebLogin: UIViewRepresentable {
    let kind: String
    let baseURL: String
    var grabTick: Int = 0
    let onTokens: (String, String) -> Void

    func makeCoordinator() -> Coord { Coord(self) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        // 每次登录独立干净会话：同站多账号互不覆盖
        cfg.websiteDataStore = .nonPersistent()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        context.coordinator.webView = wv
        if let u = URL(string: baseURL) { wv.load(URLRequest(url: u)) }
        context.coordinator.startPolling()
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if grabTick != context.coordinator.lastTick {
            context.coordinator.lastTick = grabTick
            context.coordinator.extract()
        }
    }

    final class Coord: NSObject, WKNavigationDelegate {
        var parent: SiteWebLogin
        weak var webView: WKWebView?
        private var timer: Timer?
        private var done = false
        var lastTick = 0

        init(_ p: SiteWebLogin) { parent = p }

        func startPolling() {
            timer?.invalidate()
            let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
                DispatchQueue.main.async { self?.extract() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 页面跳转完成后立即尝试（登录成功跳控制台的时刻）
            extract()
        }

        deinit { timer?.invalidate() }

        private func finish(token: String, refresh: String) {
            guard !done, !token.isEmpty else { return }
            done = true
            timer?.invalidate()
            let t = token, r = refresh
            DispatchQueue.main.async { self.parent.onTokens(t, r) }
        }

        /// 全量扫描 localStorage：精确 key 优先，其次按值形态识别 JWT / refresh token
        private static let scanJS = """
        (function(){
          function val(k){try{return localStorage.getItem(k)||''}catch(e){return ''}}
          var out={jwt:'',rt:''};
          var at=val('auth_token')||val('access_token')||val('token');
          if(at.indexOf('eyJ')===0||at.indexOf('ey')===0&&at.length>60) out.jwt=at;
          var rt=val('refresh_token')||val('refreshToken');
          if(rt) out.rt=rt;
          try{
            for(var i=0;i<localStorage.length;i++){
              var k=localStorage.key(i)||'', v=localStorage.getItem(k)||'', kl=k.toLowerCase();
              if(!out.jwt&&v.indexOf('eyJ')===0&&v.length>40&&(kl.indexOf('token')>=0||kl.indexOf('auth')>=0||kl.indexOf('jwt')>=0)) out.jwt=v;
              if(!out.rt&&kl.indexOf('refresh')>=0&&v.length>16&&v.indexOf('ey')!==0) out.rt=v;
            }
            if(!out.jwt){
              for(var j=0;j<localStorage.length;j++){
                var k2=localStorage.key(j)||'', v2=localStorage.getItem(k2)||'';
                if(v2.indexOf('eyJ')===0&&v2.length>60){out.jwt=v2;break;}
              }
            }
          }catch(e){}
          return JSON.stringify(out);
        })()
        """

        func extract() {
            guard !done, let wv = webView else { return }
            wv.evaluateJavaScript(Self.scanJS) { [weak self] res, _ in
                guard let self, !self.done else { return }
                var jwt = "", rt = ""
                if let s = res as? String, let d = s.data(using: .utf8),
                   let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                    jwt = o["jwt"] as? String ?? ""
                    rt = o["rt"] as? String ?? ""
                }
                if !jwt.isEmpty {
                    self.finish(token: jwt, refresh: rt)
                } else {
                    // New API 站兜底：读 Cookie 在 App 层调会话刷新
                    if self.parent.kind != "xingchi" {
                        self.cookieFallback()
                    }
                }
            }
        }

        private func cookieFallback() {
            guard !done, let wv = webView else { return }
            wv.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.done else { return }
                let cookie = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                guard cookie.contains("=") else { return }
                let base = self.parent.baseURL
                Task { @MainActor in
                    if let (at, newCookie) = await SiteCheckinService.shared.tryRefreshNewapi(base: base, refresh: cookie) {
                        self.finish(token: at, refresh: newCookie)
                    }
                }
            }
        }
    }
}

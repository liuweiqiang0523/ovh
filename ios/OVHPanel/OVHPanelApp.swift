import SwiftUI
import UIKit
import WebKit

@main
struct OVHPanelApp: App {
    var body: some Scene {
        WindowGroup { PanelView() }
    }
}

private enum Brand {
    static let name = "幻影狙击手"
    static let subtitle = "抢购任务与库存监控"
    static let symbol = "scope"
    static let accent = Color(red: 0.28, green: 0.35, blue: 0.85)
}

private struct PanelView: View {
    private enum Tab: Hashable { case home, panel, settings }
    @StateObject private var browser = PanelBrowser()
    @AppStorage("openConsoleOnLaunch") private var openConsoleOnLaunch = true
    @State private var tab: Tab = .home
    @State private var didSelectInitialTab = false
    @State private var editing = false

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        VStack(alignment: .leading, spacing: 12) {
                            Image("BrandMark")
                                .resizable().frame(width: 64, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 16))
                                .accessibilityHidden(true)
                            Text(Brand.name).font(.largeTitle.bold()).foregroundStyle(.white)
                            Text(Brand.subtitle).font(.subheadline).foregroundStyle(.white.opacity(0.82))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(24)
                        .background(LinearGradient(colors: [Brand.accent.opacity(0.72), Color(red: 0.05, green: 0.08, blue: 0.15)], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 24))
                        VStack(alignment: .leading, spacing: 10) {
                            Label(browser.statusTitle, systemImage: browser.statusSymbol)
                                .font(.headline)
                            if let host = browser.address?.host {
                                Text(host).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                            Button {
                                if browser.address == nil { editing = true } else { tab = .panel }
                            } label: {
                                Label(browser.address == nil ? "设置 HTTPS 地址" : "打开控制台", systemImage: "arrow.right.circle.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .padding(.top, 6)
                        }
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
                    }
                    .padding(20)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .navigationTitle("首页")
                .navigationBarTitleDisplayMode(.inline)
            }
            .tabItem { Label("首页", systemImage: "house") }.tag(Tab.home)

            NavigationStack {
                Group {
                    if browser.address != nil {
                        ZStack(alignment: .top) {
                            WebContent(webView: browser.webView)
                                .id(ObjectIdentifier(browser.webView))
                                .accessibilityHidden(!browser.hasContent || browser.failed)
                                .allowsHitTesting(browser.hasContent && !browser.failed)
                            if browser.failed || !browser.hasContent {
                                VStack(spacing: 14) {
                                    Image(systemName: browser.failed ? "wifi.exclamationmark" : Brand.symbol)
                                        .font(.system(size: 36)).foregroundStyle(Brand.accent)
                                    Text(browser.failed ? "控制台暂不可用" : "正在打开控制台").font(.headline)
                                    if browser.failed {
                                        Text("检查网络、面板地址或 HTTPS 证书后重试。")
                                            .font(.subheadline).foregroundStyle(.secondary)
                                        Button("重试") { browser.reload() }.buttonStyle(.borderedProminent)
                                        Button("检查地址") { editing = true }
                                    } else {
                                        ProgressView().accessibilityLabel("正在加载")
                                    }
                                }
                                .multilineTextAlignment(.center)
                                .padding(24)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(Color(uiColor: .systemBackground))
                            }
                            if browser.hasContent && browser.loading && !browser.failed {
                                GeometryReader { proxy in
                                    Rectangle().fill(Brand.accent)
                                        .frame(width: proxy.size.width * browser.progress, height: 2)
                                }
                                .frame(height: 2).allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                    } else {
                        VStack(spacing: 16) {
                            Image(systemName: Brand.symbol).font(.largeTitle).foregroundStyle(Brand.accent)
                            Text("尚未配置地址").font(.headline)
                            Button("设置 HTTPS 地址") { editing = true }.buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .navigationTitle("控制台")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button { browser.webView.goBack() } label: { Label("返回", systemImage: "chevron.backward") }
                            .disabled(!browser.canGoBack)
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button { browser.reload() } label: { Label("刷新", systemImage: "arrow.clockwise") }
                            .disabled(browser.address == nil)
                    }
                }
            }
            .tabItem { Label("控制台", systemImage: Brand.symbol) }.tag(Tab.panel)

            NavigationStack {
                Form {
                    Section {
                        Button { editing = true } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("面板地址", systemImage: "link").foregroundStyle(.primary)
                                Text(browser.address?.absoluteString ?? "尚未配置")
                                    .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    } footer: { Text("地址仅保存在设备上。登录由现有网页处理。") }
                    Section("启动") {
                        Toggle("启动时直达控制台", isOn: $openConsoleOnLaunch)
                    }
                    Section("关于") {
                        LabeledContent("应用", value: Brand.name)
                        LabeledContent("版本", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–")
                    }
                }
                .navigationTitle("设置")
            }
            .tabItem { Label("设置", systemImage: "gearshape") }.tag(Tab.settings)
        }
        .tint(Brand.accent)
        .onAppear {
            guard !didSelectInitialTab else { return }
            didSelectInitialTab = true
            if openConsoleOnLaunch && browser.address != nil { tab = .panel }
        }
        .sheet(isPresented: $editing) {
            AddressEditor(initialValue: browser.address?.absoluteString ?? "") {
                browser.connect(to: $0)
                tab = .panel
            }
        }
    }
}

private struct AddressEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var value: String
    private let save: (URL) -> Void

    init(initialValue: String, save: @escaping (URL) -> Void) {
        _value = State(initialValue: initialValue)
        self.save = save
    }

    var body: some View {
        let address = PanelAddress.parse(value)
        NavigationStack {
            Form {
                Section {
                    TextField("https://", text: $value)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("面板 HTTPS 地址")
                } footer: {
                    Text("填写完整的 HTTPS 地址，可包含端口与路径；不要附带账号、查询参数或片段。地址仅保存在 App 设置中。")
                }
            }
            .navigationTitle("面板地址")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let address else { return }
                        save(address)
                        dismiss()
                    }
                    .disabled(address == nil)
                }
            }
        }
    }
}

private struct WebContent: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

@MainActor
private final class PanelBrowser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published private(set) var address: URL?
    @Published private(set) var failed = false
    @Published private(set) var canGoBack = false
    @Published private(set) var hasContent = false
    @Published private(set) var loading = false
    @Published private(set) var progress: CGFloat = 0
    private var observations: [NSKeyValueObservation] = []
    private var activeNavigation: WKNavigation?

    var statusTitle: String {
        if address == nil { return "未配置地址" }
        if failed { return "控制台暂不可用" }
        if loading || !hasContent { return "正在打开控制台" }
        return "控制台已加载"
    }

    var statusSymbol: String {
        if address == nil { return "link.badge.plus" }
        if failed { return "exclamationmark.circle" }
        return loading || !hasContent ? "hourglass" : "checkmark.circle.fill"
    }
    private static let addressKey = "panelHTTPSAddress"
    @Published private(set) var webView = WKWebView()

    override init() {
        super.init()
        setupWebView()
        if let stored = UserDefaults.standard.string(forKey: Self.addressKey),
           let url = PanelAddress.parse(stored) {
            address = url
            open(url)
        }
    }

    func connect(to url: URL) {
        if url == address { return }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView = WKWebView()
        setupWebView()
        canGoBack = false
        hasContent = false
        address = url
        UserDefaults.standard.set(url.absoluteString, forKey: Self.addressKey)
        open(url)
    }

    private func setupWebView() {
        // The default persistent WebKit store keeps the existing web login and preferences.
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.alwaysBounceVertical = true
        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(refreshRequested), for: .valueChanged)
        webView.scrollView.refreshControl = refresh
        observations = [
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    guard let self, self.webView === view else { return }
                    self.progress = CGFloat(view.estimatedProgress)
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    guard let self, self.webView === view else { return }
                    self.canGoBack = view.canGoBack
                }
            }
        ]
    }

    @objc private func refreshRequested() { reload() }

    private func open(_ url: URL) {
        failed = false
        loading = true
        progress = 0
        activeNavigation = webView.load(URLRequest(url: url, timeoutInterval: 25))
        if activeNavigation == nil { finish(failed: true) }
    }

    func reload() {
        guard let address else { return }
        if failed || webView.url == nil {
            open(address)
        } else {
            loading = true
            progress = 0
            activeNavigation = webView.reload()
            if activeNavigation == nil { open(address) }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, let address else {
            decisionHandler(.cancel)
            return
        }
        if action.targetFrame?.isMainFrame == false || PanelAddress.sameOrigin(url, as: address) {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, PanelAddress.isHTTPS(url) {
                UIApplication.shared.open(url)
            } else if action.targetFrame?.isMainFrame == true {
                finish(failed: true)
            }
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, let url = action.request.url, let address {
            if PanelAddress.sameOrigin(url, as: address) {
                webView.load(action.request)
            } else if action.navigationType == .linkActivated, PanelAddress.isHTTPS(url) {
                UIApplication.shared.open(url)
            }
        }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        activeNavigation = navigation
        failed = false
        loading = true
        progress = 0
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard navigation === activeNavigation else { return }
        hasContent = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === activeNavigation else { return }
        hasContent = true
        finish(failed: false)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handle(error, navigation: navigation)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handle(error, navigation: navigation)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        hasContent = false
        finish(failed: true)
    }

    private func handle(_ error: Error, navigation: WKNavigation?) {
        guard navigation === activeNavigation else { return }
        let error = error as NSError
        let cancelled = error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled
        finish(failed: !cancelled || !hasContent)
    }

    private func finish(failed: Bool) {
        activeNavigation = nil
        self.failed = failed
        loading = false
        canGoBack = webView.canGoBack
        webView.scrollView.refreshControl?.endRefreshing()
    }
}

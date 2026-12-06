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
    @State private var tab: Tab = .home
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
                            Label(browser.address == nil ? "未配置地址" : "已保存地址", systemImage: browser.address == nil ? "link.badge.plus" : "checkmark.circle.fill")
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
                        VStack(spacing: 0) {
                            if browser.failed {
                                Label("无法加载，请检查网络、地址及 HTTPS 证书。", systemImage: "exclamationmark.triangle")
                                    .font(.footnote).padding(12)
                            }
                            WebContent(webView: browser.webView)
                                .id(ObjectIdentifier(browser.webView))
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
    private static let addressKey = "panelHTTPSAddress"
    @Published private(set) var webView = WKWebView()

    override init() {
        super.init()
        setupWebView()
        if let stored = UserDefaults.standard.string(forKey: Self.addressKey),
           let url = PanelAddress.parse(stored) {
            address = url
            webView.load(URLRequest(url: url))
        }
    }

    func connect(to url: URL) {
        if url != address {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView = WKWebView()
            setupWebView()
            canGoBack = false
        }
        address = url
        UserDefaults.standard.set(url.absoluteString, forKey: Self.addressKey)
        failed = false
        webView.load(URLRequest(url: url))
    }

    private func setupWebView() {
        // The default persistent WebKit store keeps the existing web login and preferences.
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    func reload() {
        guard let address else { return }
        if failed || webView.url == nil {
            failed = false
            webView.load(URLRequest(url: address))
        } else {
            webView.reload()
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
                failed = true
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

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        failed = false
        canGoBack = webView.canGoBack
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handle(error, in: webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handle(error, in: webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        failed = true
        canGoBack = false
    }

    private func handle(_ error: Error, in webView: WKWebView) {
        let nsError = error as NSError
        guard nsError.domain != NSURLErrorDomain || nsError.code != NSURLErrorCancelled else { return }
        failed = true
        canGoBack = webView.canGoBack
    }
}

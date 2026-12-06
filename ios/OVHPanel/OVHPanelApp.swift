import SwiftUI

extension View {
    @ViewBuilder func panelPrimaryAction() -> some View {
        if #available(iOS 26.0, *) {
            self.buttonStyle(.glassProminent)
        } else {
            self.buttonStyle(.borderedProminent)
        }
    }
}

@main
struct OVHPanelApp: App {
    var body: some Scene { WindowGroup { PanelView() } }
}

@MainActor
private struct PanelView: View {
    private enum Tab: Hashable { case home, stock, queue, monitoring, settings }
    @AppStorage("panelHTTPSAddress") private var storedAddress = ""
    @StateObject private var model = DashboardModel()
    @State private var tab: Tab = .home
    @State private var editing = false
    @State private var signingOut = false
    private var address: URL? { PanelAddress.parse(storedAddress) }

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                HomeScreen(model: model, address: address, settings: { tab = .settings },
                           stock: { tab = .stock }, queue: { tab = .queue }, monitoring: { tab = .monitoring })
                    .navigationDestination(for: ManagementRoute.self) { _ in
                        ServiceManagementScreen(model: model.management).id(model.sessionID)
                    }
                    .navigationDestination(for: ServiceTarget.self) { target in
                        ServiceManagementDetail(model: model.management, target: target).id(model.sessionID)
                    }
            }
            .id(model.sessionID)
            .tabItem { Label("首页", systemImage: "house") }.tag(Tab.home)
            NavigationStack {
                StockScreen(model: model, goHome: { tab = .home })
                    .navigationDestination(for: StockRoute.self) { StockDetail(model: model, planCode: $0.planCode) }
            }
            .id(model.sessionID)
            .tabItem { Label("库存", systemImage: "shippingbox") }.tag(Tab.stock)
            NavigationStack {
                QueueScreen(model: model, goHome: { tab = .home })
                    .navigationDestination(for: QueueRoute.self) { QueueDetail(model: model, taskID: $0.taskID) }
            }
            .id(model.sessionID)
            .tabItem { Label("队列", systemImage: "list.bullet.rectangle") }.tag(Tab.queue)
            NavigationStack {
                MonitoringScreen(model: model, goHome: { tab = .home })
                    .navigationDestination(for: Subscription.Identity.self) { SubscriptionDetail(model: model, id: $0) }
            }
            .id(model.sessionID)
            .tabItem { Label("监控", systemImage: "waveform.path") }.tag(Tab.monitoring)
            NavigationStack { settingsScreen }
                .tabItem { Label("设置", systemImage: "gearshape") }.tag(Tab.settings)
        }
        .tint(Color(red: 0.28, green: 0.35, blue: 0.85))
        .task(id: address) {
            if let address { await model.connect(PanelAPI(address: address)) }
            else { model.disconnect() }
        }
        .sheet(isPresented: $editing) {
            AddressEditor(initialValue: storedAddress) { url in
                if url != address {
                    model.disconnect()
                    storedAddress = url.absoluteString
                }
                tab = .home
            }
        }
    }

    private var settingsScreen: some View {
        Form {
            Section {
                Button { editing = true } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("面板地址", systemImage: "link")
                        Text(address?.absoluteString ?? "尚未配置").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let address {
                    Link(destination: address) { Label("在系统浏览器打开控制台", systemImage: "arrow.up.right.square") }
                }
            } header: { Text("连接") } footer: {
                Text("地址仅保存在本机。浏览器不会收到原生令牌，并可能要求单独登录。")
            }
            if model.signedIn {
                Section {
                    Button("退出原生会话", role: .destructive) { signingOut = true }
                        .disabled(model.isMutating)
                } footer: { Text("清除本机原生会话及快照，不退出浏览器会话，也不停止服务端任务。") }
            }
            Section("关于") {
                LabeledContent("应用", value: "幻影狙击手")
                LabeledContent("版本", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–")
            }
        }
        .navigationTitle("设置")
        .confirmationDialog("退出原生会话？", isPresented: $signingOut, titleVisibility: .visible) {
            Button("退出", role: .destructive) { model.signOut(); tab = .home }
            Button("取消", role: .cancel) {}
        }
    }
}

private struct AddressEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var value: String
    let save: (URL) -> Void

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
#if os(iOS)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
#endif
                        .autocorrectionDisabled()
                        .accessibilityLabel("面板 HTTPS 地址")
                } footer: {
                    Text("可包含端口与路径；不要附带账号、查询参数或片段。保存新地址会清除当前会话和快照。")
                }
            }
            .navigationTitle("面板地址")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存并连接") {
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

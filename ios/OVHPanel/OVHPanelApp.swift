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
    @AppStorage("panelHTTPSAddress") private var storedAddress = ""
    @StateObject private var privacy = NetworkPrivacy()
    @StateObject private var model = DashboardModel(receiptStorage: LocalServiceReceiptStorage.app)
    private var address: URL? { PanelAddress.parse(storedAddress) }

    var body: some View {
        let address = self.address
        // Keep the address task on a concrete root when admission swaps children.
        ZStack {
            if model.access == .ready {
                BusinessTabs(storedAddress: $storedAddress, model: model)
                    .id(model.sessionID)
            } else {
                LoginScreen(storedAddress: $storedAddress, model: model)
            }
        }
        .environmentObject(privacy)
        .tint(Color(red: 0.28, green: 0.35, blue: 0.85))
        .task(id: address) {
            guard !Task.isCancelled, address == PanelAddress.parse(storedAddress) else { return }
            if let address { await model.connect(PanelAPI(address: address)) }
            else { model.disconnect() }
        }
    }
}

@MainActor
private struct BusinessTabs: View {
    private enum Tab: Hashable { case home, services, stock, queue, monitoring }
    @Binding var storedAddress: String
    @ObservedObject var model: DashboardModel
    @EnvironmentObject private var privacy: NetworkPrivacy
    @State private var tab: Tab = .home
    @State private var editing = false
    @State private var showingSettings = false
    @State private var signingOut = false
    private var address: URL? { PanelAddress.parse(storedAddress) }

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                HomeScreen(model: model, address: address, settings: { showingSettings = true },
                           stock: { tab = .stock }, queue: { tab = .queue }, monitoring: { tab = .monitoring })
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            Button { showingSettings = true } label: { Label("设置", systemImage: "gearshape") }
                        }
                    }
            }
            .id(model.sessionID)
            .tabItem { Label("首页", systemImage: "house") }.tag(Tab.home)
            NavigationStack {
                Group {
                    if model.signedIn && model.access == .ready {
                        ServiceManagementScreen(model: model.management)
                    } else {
                        List { AccessRow(goHome: { tab = .home }) }.navigationTitle("服务器管理")
                    }
                }
                .navigationDestination(for: ServiceTarget.self) { target in
                    ServiceManagementDetail(model: model.management, target: target)
                }
            }
            .id(model.sessionID)
            .tabItem { Label("服务器", systemImage: "server.rack") }.tag(Tab.services)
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
        }
        .environmentObject(privacy)
        .tint(Color(red: 0.28, green: 0.35, blue: 0.85))
        .sheet(isPresented: $showingSettings, onDismiss: { editing = false }) {
            NavigationStack {
                settingsScreen.toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成") { showingSettings = false }
                    }
                }
            }
            .sheet(isPresented: $editing) {
                AddressEditor(initialValue: storedAddress) { url in
                    if url != address {
                        model.disconnect()
                        storedAddress = url.absoluteString
                        tab = .home
                        showingSettings = false
                    }
                }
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
            Section {
                Toggle("隐藏网络标识", isOn: $privacy.hidden)
            } header: { Text("隐私") } footer: {
                Text("在日志和服务器管理中隐藏 IP、MAC 和主机标识等信息。仅影响本机显示，不会修改服务或日志，也不会清理任意敏感文字。")
            }
            if model.access == .ready {
                Section {
                    NavigationLink {
                        AccountInventoryScreen(model: model.inventory)
                    } label: {
                        Label("OVH 账户与出口", systemImage: "person.2")
                    }
                } header: { Text("账户") } footer: {
                    Text("只读查看子公司、默认标记、凭据状态以及代理/指纹配置，不会修改账户。")
                }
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
            Button("退出", role: .destructive) { model.signOut(); tab = .home; showingSettings = false }
            Button("取消", role: .cancel) {}
        }
    }
}

@MainActor
private struct LoginScreen: View {
    @Binding var storedAddress: String
    @ObservedObject var model: DashboardModel
    @State private var addressDraft = ""
    @State private var username = ""
    @State private var password = ""
    @FocusState private var focus: Field?
    private enum Field { case address, username, password }
    private var address: URL? { PanelAddress.parse(addressDraft) }
    private var unchanged: Bool { address == PanelAddress.parse(storedAddress) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Image("BrandMark").resizable().scaledToFit().frame(width: 64, height: 64)
                            .accessibilityHidden(true)
                        Text("幻影狙击手").font(.title.bold()).accessibilityAddTraits(.isHeader)
                        Text("连接你的面板").foregroundStyle(.secondary)
                    }.padding(.vertical, 12)
                }
                Section {
                    TextField("https://", text: $addressDraft)
#if os(iOS)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
#endif
                        .autocorrectionDisabled()
                        .focused($focus, equals: .address)
                        .accessibilityLabel("面板 HTTPS 地址")
                        .accessibilityIdentifier("login.address")
                        .disabled(model.isConnecting && model.access == .loginRequired)
                    if !unchanged || model.access == .unconfigured || (model.access == .checking && !model.isConnecting) {
                        Button(unchanged ? "重试连接" : "保存并连接", action: connect)
                            .disabled(address == nil)
                    }
                } header: { Text("面板 HTTPS 地址") } footer: {
                    Text("可包含端口与路径；不含账号、查询参数或片段。只保存 HTTPS 地址，不保存密码或原生会话令牌。")
                }
                if unchanged {
                    if let error = model.connectionError {
                        Section { Notice(text: error.message).accessibilityIdentifier("login.error") }
                    }
                    if model.access == .checking && model.isConnecting {
                        Section { ProgressView("正在检查面板…") }
                    }
                    if model.access == .setupRequired {
                        Section("初始化面板") {
                            Notice(text: PanelError.setupRequired.message)
                            if let address { Link("在系统浏览器初始化", destination: address) }
                            Button("重新检查", action: connect)
                        }
                    }
                    if model.access == .loginRequired {
                        Section("登录面板") {
                            TextField("用户名", text: $username)
#if os(iOS)
                                .textContentType(.username)
                                .textInputAutocapitalization(.never)
#endif
                                .autocorrectionDisabled()
                                .focused($focus, equals: .username)
                                .submitLabel(.next)
                                .onSubmit { focus = .password }
                                .accessibilityLabel("用户名")
                            SecureField("密码", text: $password)
#if os(iOS)
                                .textContentType(.password)
#endif
                                .focused($focus, equals: .password)
                                .submitLabel(.go)
                                .onSubmit(signIn)
                                .accessibilityLabel("密码")
                            Button("登录", action: signIn)
                                .panelPrimaryAction()
                                .disabled(!canSignIn)
                                .accessibilityIdentifier("login.submit")
                            Button("重新检查", action: connect)
                                .disabled(model.isConnecting)
                                .accessibilityIdentifier("login.recheck")
                            if model.isConnecting { ProgressView("正在登录…") }
                        }
                    }
                }
            }
            .navigationTitle("连接与登录")
        }
        .onAppear { addressDraft = storedAddress }
        .onChange(of: storedAddress) { addressDraft = $0 }
        .onChange(of: addressDraft) { _ in password = "" }
        .onChange(of: model.sessionID) { _ in username = ""; password = "" }
    }

    private var canSignIn: Bool {
        unchanged && model.access == .loginRequired && !model.isConnecting &&
        !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
    }

    private func connect() {
        guard let address, !(unchanged && model.isConnecting) else { return }
        focus = nil
        password = ""
        if address != PanelAddress.parse(storedAddress) {
            model.disconnect()
            storedAddress = address.absoluteString
        } else {
            let session = model.sessionID
            Task {
                guard address == self.address, address == PanelAddress.parse(storedAddress) else { return }
                await model.recheckConnection(expectedSession: session)
            }
        }
    }

    private func signIn() {
        guard canSignIn, let address else { return }
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = password
        let session = model.sessionID
        password = ""
        focus = nil
        Task {
            guard session == model.sessionID, address == self.address,
                  address == PanelAddress.parse(storedAddress) else { return }
            await model.signIn(username: user, password: input)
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

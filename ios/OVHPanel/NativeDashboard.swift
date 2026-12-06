import SwiftUI

struct StockRoute: Hashable { let planCode: String }
struct QueueRoute: Hashable { let taskID: String }

@MainActor
struct HomeScreen: View {
    @ObservedObject var model: DashboardModel
    let address: URL?
    let settings: () -> Void
    let stock: () -> Void
    let queue: () -> Void
    let monitoring: () -> Void
    @State private var username = ""
    @State private var passphrase = ""

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image("BrandMark").resizable().scaledToFit().frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("幻影狙击手").font(.title2.bold())
                        Text(address?.host ?? "尚未连接面板").font(.footnote).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 6)
            }
            if let error = model.connectionError { Section { Notice(text: error.message) } }
            switch model.access {
            case .unconfigured:
                Section { Button("设置 HTTPS 地址", action: settings) }
            case .checking:
                Section {
                    if model.isConnecting { ProgressView("正在检查面板…") }
                    else {
                        Button("重试连接", action: reconnect)
                        Button("检查地址", action: settings)
                    }
                }
            case .setupRequired:
                Section {
                    Notice(text: PanelError.setupRequired.message)
                    Button("前往设置", action: settings)
                    Button("重新检查", action: reconnect)
                }
            case .loginRequired:
                Section("登录面板") {
                    TextField("用户名", text: $username)
#if os(iOS)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
#endif
                        .autocorrectionDisabled()
                    SecureField("密码", text: $passphrase)
#if os(iOS)
                        .textContentType(.password)
#endif
                    Button("登录", action: signIn)
                        .disabled(model.isConnecting || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passphrase.isEmpty)
                    if model.isConnecting { ProgressView("正在登录…") }
                }
            case .ready:
                Section {
                    shortcut("库存", icon: "shippingbox", value: summary(model.catalog) { "\($0.servers.count) 种机型" }, action: stock)
                    shortcut("队列", icon: "list.bullet.rectangle", value: summary(model.queue) { "\($0.count) 项任务" }, action: queue)
                    shortcut("监控", icon: "waveform.path", value: summary(model.monitor) { $0.running ? "运行中" : "已停止" }, action: monitoring)
                } header: { Text("概况") } footer: { Text("任务和监控在服务端运行，关闭 App 不会停止它们。") }
            }
        }
        .navigationTitle("首页")
        .panelRefresh(model, .all)
        .onChange(of: model.sessionID) { _ in username = ""; passphrase = "" }
    }

    private func reconnect() {
        guard let address else { return }
        Task { await model.connect(PanelAPI(address: address)) }
    }

    private func signIn() {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = passphrase
        let session = model.sessionID
        passphrase = ""
        Task {
            guard session == model.sessionID else { return }
            await model.signIn(username: user, password: input)
        }
    }

    private func shortcut(_ title: String, icon: String, value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { LabeledContent { Text(value) } label: { Label(title, systemImage: icon) } }
    }

    private func summary<T>(_ data: DashboardSection<T>, format: (T) -> String) -> String {
        if let value = data.value { return format(value) + (data.error == nil ? "" : " · 上次结果") }
        if data.error != nil { return "读取失败" }
        return model.isRefreshing ? "读取中…" : "未读取"
    }
}

@MainActor
struct StockScreen: View {
    @ObservedObject var model: DashboardModel
    let goHome: () -> Void
    @State private var query = ""

    var body: some View {
        List {
            if model.access != .ready { AccessRow(goHome: goHome) }
            else {
                SnapshotSection(title: "默认 OVH 账户", data: model.catalog, loading: model.isRefreshing) { catalog in
                    if catalog.cacheInfo?.usingExpiredCache == true { Notice(text: "面板返回的是过期库存缓存。") }
                    let plans = catalog.filtered(by: query)
                    if plans.isEmpty { Text(catalog.servers.isEmpty ? "目录没有返回机型" : "没有匹配的机型").foregroundStyle(.secondary) }
                    ForEach(plans) { plan in
                        NavigationLink(value: StockRoute(planCode: plan.id)) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(plan.title).font(.headline)
                                Text(plan.planCode).font(.caption.monospaced()).foregroundStyle(.secondary)
                                if plan.stockStale == true { Notice(text: "库存未能更新") }
                                else if plan.datacenters.isEmpty { Text("暂无机房数据").font(.caption).foregroundStyle(.secondary) }
                                else {
                                    Text("\(plan.availableSiteCount) / \(plan.datacenters.count) 个机房报告可订")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }.padding(.vertical, 3)
                        }
                    }
                }
            }
        }
        .navigationTitle("库存")
        .searchable(text: $query, prompt: "机型、配置或机房")
        .panelRefresh(model, .stock)
    }
}

@MainActor
struct StockDetail: View {
    @ObservedObject var model: DashboardModel
    let planCode: String

    var body: some View {
        List {
            SnapshotSection(title: "规格", data: model.catalog, loading: model.isRefreshing) { catalog in
                if catalog.cacheInfo?.usingExpiredCache == true { Notice(text: "面板返回的是过期库存缓存。") }
                if let plan = catalog.servers.first(where: { $0.id == planCode }) {
                    LabeledContent("机型", value: plan.title)
                    LabeledContent("代码", value: plan.planCode)
                    LabeledContent("CPU", value: plan.cpu ?? "—")
                    LabeledContent("内存", value: plan.memory ?? "—")
                    LabeledContent("存储", value: plan.storage ?? "—")
                } else { Text("当前目录中没有此机型") }
            }
            if let plan = model.catalog.value?.servers.first(where: { $0.id == planCode }) {
                Section("机房库存") {
                    if plan.stockStale == true { Notice(text: "此机型库存未能更新。") }
                    if plan.datacenters.isEmpty { Text("暂无机房库存数据").foregroundStyle(.secondary) }
                    ForEach(Array(plan.datacenters.enumerated()), id: \.offset) { entry in
                        let site = entry.element
                        LabeledContent {
                            Text(site.availabilityLabel).foregroundStyle(site.isAvailable && plan.stockStale != true && model.catalog.error == nil && model.catalog.value?.cacheInfo?.usingExpiredCache != true ? Color.green : Color.secondary)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(site.dcName ?? site.datacenter)
                                if site.dcName != nil { Text(site.datacenter).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("机型详情")
        .panelRefresh(model, .stock)
    }
}

@MainActor
struct MonitoringScreen: View {
    @ObservedObject var model: DashboardModel
    let goHome: () -> Void

    var body: some View {
        List {
            if model.access != .ready { AccessRow(goHome: goHome) }
            else {
                SnapshotSection(title: "监控引擎", data: model.monitor, loading: model.isRefreshing) { status in
                    Label(status.running ? "运行中" : "已停止", systemImage: status.running ? "waveform.path" : "stop.circle")
                    LabeledContent("检查间隔", value: "\(status.checkInterval) 秒")
                    LabeledContent("订阅数量", value: status.subscriptionsCount.formatted())
                    if let issues = status.regionIssues, !issues.isEmpty {
                        Notice(text: "\(issues.count) 项订阅存在区域查询问题。")
                        let codes = Array(Set(issues.compactMap(\.planCode))).sorted()
                        if !codes.isEmpty { Text(codes.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                SnapshotSection(title: "订阅", data: model.subscriptions, loading: model.isRefreshing) { subscriptions in
                    if subscriptions.isEmpty { Text("没有监控订阅").foregroundStyle(.secondary) }
                    ForEach(subscriptions) { sub in
                        NavigationLink(value: sub.id) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(sub.serverName ?? sub.planCode).font(.headline)
                                Text(sub.planCode + (sub.paused == true ? " · 已暂停" : "")).font(.caption).foregroundStyle(.secondary)
                                if let options = sub.options, !options.isEmpty {
                                    Text(options.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("监控")
        .panelRefresh(model, .monitoring)
    }
}

@MainActor
struct SubscriptionDetail: View {
    @ObservedObject var model: DashboardModel
    let id: Subscription.Identity

    var body: some View {
        List {
            SnapshotSection(title: "订阅", data: model.subscriptions, loading: model.isRefreshing) { subs in
                if let sub = subs.first(where: { $0.id == id }) {
                    LabeledContent("机型", value: sub.serverName ?? sub.planCode)
                    LabeledContent("代码", value: sub.planCode)
                    LabeledContent("已暂停", value: sub.paused == true ? "是" : "否")
                    if let sites = sub.datacenters, !sites.isEmpty { LabeledContent("机房", value: sites.joined(separator: " · ")) }
                    if let options = sub.options, !options.isEmpty { LabeledContent("选配", value: options.joined(separator: " · ")) }
                } else { Text("当前列表中没有此订阅") }
            }
            if let sub = model.subscriptions.value?.first(where: { $0.id == id }) {
                Section("最近库存状态") {
                    let stock = sub.lastStatus ?? [:]
                    if stock.isEmpty { Text("暂无库存记录").foregroundStyle(.secondary) }
                    ForEach(stock.keys.sorted(), id: \.self) { key in
                        LabeledContent(key, value: stock[key] ?? "—")
                    }
                }
            }
        }
        .navigationTitle("订阅详情")
        .panelRefresh(model, .monitoring)
    }
}

struct Notice: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary)
    }
}

struct AccessRow: View {
    let goHome: () -> Void
    var body: some View {
        Section {
            Text("请先在首页连接或登录面板。")
            Button("前往首页", action: goHome)
        }
    }
}

struct SnapshotSection<Value, Content: View>: View {
    let title: String
    let data: DashboardSection<Value>
    let loading: Bool
    @ViewBuilder let content: (Value) -> Content

    var body: some View {
        Section {
            if let error = data.error {
                Notice(text: data.value == nil ? error.message : "刷新失败，显示上次结果。\(error.message)")
            }
            if let value = data.value { content(value) }
            else if data.error == nil {
                if loading { ProgressView("正在读取…") }
                else { Text("尚未读取，请刷新。").foregroundStyle(.secondary) }
            }
        } header: { Text(title) } footer: {
            if let updatedAt = data.updatedAt {
                Text("读取时间：\(updatedAt.formatted(.dateTime.month().day().hour().minute().second()))")
            }
        }
    }
}

extension View {
    @MainActor
    func panelRefresh(_ model: DashboardModel, _ scope: DashboardModel.ReadScope) -> some View {
        self.toolbar {
            if model.access == .ready {
#if os(iOS)
                ToolbarItem(placement: .navigationBarTrailing) { refreshButton(model, scope) }
#else
                ToolbarItem { refreshButton(model, scope) }
#endif
            }
        }
        .refreshable { await model.refresh(scope) }
    }

    @MainActor
    private func refreshButton(_ model: DashboardModel, _ scope: DashboardModel.ReadScope) -> some View {
        Button { Task { await model.refresh(scope) } } label: {
            if model.isRefreshing { ProgressView().accessibilityLabel("正在刷新") }
            else { Label("刷新", systemImage: "arrow.clockwise") }
        }.disabled(model.isRefreshing || model.isChangingQueue)
    }
}

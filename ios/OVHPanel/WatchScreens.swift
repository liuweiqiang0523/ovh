import SwiftUI

@MainActor
struct LogsScreen: View {
    @ObservedObject var model: DashboardModel
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("maskPanelLogAddresses") private var masked = true
    @State private var live = true
    @State private var query = ""
    @State private var level = ""
    @State private var page = 0
    @State private var approval: DashboardModel.WatchApproval?
    private let levels = ["INFO", "WARNING", "ERROR", "DEBUG"]
    private let pageSize = 60

    var body: some View {
        List {
            Section("显示") {
                Picker("级别", selection: $level) {
                    Text("全部").tag("")
                    ForEach(levels, id: \.self) { Text($0).tag($0) }
                }
                Toggle("自动刷新（5 秒）", isOn: $live)
                Toggle("隐藏日志中的 IP 地址", isOn: $masked)
            }
            WatchFeedback(model: model, logs: true)
            SnapshotSection(title: "系统日志", data: model.logs, loading: model.isRefreshing) { logs in
                let counts = Dictionary(grouping: logs, by: \.level).mapValues(\.count)
                Text("共 \(logs.count) 条 · " + levels.map { "\($0) \(counts[$0, default: 0])" }.joined(separator: " · "))
                    .font(.footnote)
                let filtered = logs.reversed().filter { $0.matches(query, level: level, masked: masked) }
                let pages = max(1, (filtered.count + pageSize - 1) / pageSize)
                let current = min(page, pages - 1)
                if filtered.isEmpty { Text(logs.isEmpty ? "没有日志" : "没有匹配的日志").foregroundStyle(.secondary) }
                else {
                    ForEach(Array(filtered.dropFirst(current * pageSize).prefix(pageSize))) { entry in
                        row(entry)
                    }
                    if pages > 1 {
                        HStack {
                            Button("上一页") { page = current - 1 }.disabled(current == 0)
                            Spacer()
                            Text("\(current + 1) / \(pages) · \(filtered.count) 条")
                            Spacer()
                            Button("下一页") { page = current + 1 }.disabled(current + 1 >= pages)
                        }.buttonStyle(.borderless)
                    }
                }
                if !logs.isEmpty {
                    Button("清空所有日志", role: .destructive) { approval = model.prepareWatch(.clearLogs) }
                        .disabled(!model.canManageWatch || model.logs.error != nil)
                }
            }
        }
        .navigationTitle("日志")
        .searchable(text: $query, prompt: "消息或来源")
        .onChange(of: query) { _ in page = 0 }
        .onChange(of: level) { _ in page = 0 }
        .onChange(of: masked) { _ in page = 0 }
        .panelRefresh(model, .logs)
        .watchConfirmation(model, $approval)
        .task(id: model.sessionID) { await model.refreshWatchOnEntry(.logs) }
        .task(id: live && scenePhase == .active) {
            if live && scenePhase == .active { await model.pollWatch(.logs, seconds: 5) }
        }
    }

    private func row(_ log: PanelLog) -> some View {
        let shown = log.display(masked: masked)
        return VStack(alignment: .leading, spacing: 4) {
            Text("\(log.level) · \(shown.source)").font(.caption.bold())
                .foregroundStyle(log.level == "ERROR" ? Color.red : log.level == "WARNING" ? Color.orange : Color.secondary)
            Text(log.timestamp).font(.caption.monospaced()).foregroundStyle(.secondary)
            Text(shown.message).font(.callout).textSelection(.enabled)
        }
    }
}

@MainActor
struct VPSMonitorScreen: View {
    @ObservedObject var model: DashboardModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var query = ""
    @State private var seconds = ""
    @State private var approval: DashboardModel.WatchApproval?
    @State private var adding = false

    var body: some View {
        List {
            WatchFeedback(model: model)
            SnapshotSection(title: "VPS 监控引擎", data: model.vpsStatus, loading: model.isRefreshing) { status in
                LabeledContent("状态", value: status.running ? "运行中" : "已停止")
                LabeledContent("检查间隔", value: "\(status.checkInterval) 秒")
                LabeledContent("订阅数量", value: status.subscriptionsCount.formatted())
                Button(status.running ? "停止监控" : "启动监控") { approval = model.prepareWatch(.vpsRunning(!status.running)) }
                    .disabled(!model.canManageWatch || model.vpsStatus.error != nil)
                HStack {
                    TextField("新间隔（秒，至少 60）", text: $seconds)
                        .panelNumberInput()
                    Button("更改") {
                        if let value = Int(seconds) { approval = model.prepareWatch(.vpsInterval(value)) }
                    }.buttonStyle(.borderless)
                        .disabled(!model.canManageWatch || model.vpsStatus.error != nil ||
                                  Int(seconds).map { !VPSConfig.intervalValid($0) || $0 == status.checkInterval } != false)
                }
            }
            SnapshotSection(title: "VPS 订阅", data: model.vpsSubscriptions, loading: model.isRefreshing) { rows in
                let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
                let filtered = rows.filter { needle.isEmpty || "\($0.planCode) \($0.ovhSubsidiary) \($0.datacenters.joined(separator: " "))".localizedCaseInsensitiveContains(needle) }
                if filtered.isEmpty { Text(rows.isEmpty ? "没有 VPS 订阅" : "没有匹配的订阅").foregroundStyle(.secondary) }
                ForEach(filtered) { sub in
                    NavigationLink {
                        VPSSubscriptionScreen(model: model, id: sub.id)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(sub.planCode).font(.headline)
                            Text(sub.ovhSubsidiary + (sub.retired == true ? " · 已停售" : "") + (sub.autoOrder == true ? " · 自动下单" : ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Button("添加订阅") { adding = true }.disabled(!model.canManageWatch || model.vpsSubscriptions.error != nil)
                if !rows.isEmpty {
                    Button("清空所有 VPS 订阅", role: .destructive) { approval = model.prepareWatch(.clearVPS) }
                        .disabled(!model.canManageWatch || model.vpsSubscriptions.error != nil)
                }
            }
        }
        .navigationTitle("VPS 监控")
        .searchable(text: $query, prompt: "机型、子公司或机房")
        .panelRefresh(model, .vps)
        .watchConfirmation(model, $approval)
        .sheet(isPresented: $adding) { VPSEditor(model: model, subscription: nil) }
        .task(id: model.sessionID) { await model.refreshWatchOnEntry(.vps) }
        .task(id: scenePhase == .active && !adding) {
            if scenePhase == .active && !adding { await model.pollWatch(.vpsEngine, seconds: 30) }
        }
    }
}

@MainActor
private struct VPSSubscriptionScreen: View {
    @ObservedObject var model: DashboardModel
    let id: String
    @State private var approval: DashboardModel.WatchApproval?
    @State private var editing = false

    var body: some View {
        List {
            WatchFeedback(model: model)
            SnapshotSection(title: "订阅配置", data: model.vpsSubscriptions, loading: model.isRefreshing) { rows in
                if let sub = rows.first(where: { $0.id == id }) {
                    let config = sub.config
                    if sub.retired == true { Notice(text: "当前子公司已停售此机型。") }
                    VPSConfigRows(plan: sub.planCode, config: config)
                    LabeledContent("创建时间", value: sub.createdAt)
                    Button("编辑订阅") { editing = true }
                        .disabled(!canChange(sub))
                        .sheet(isPresented: $editing) { VPSEditor(model: model, subscription: sub) }
                    Button("删除订阅", role: .destructive) { approval = model.prepareWatch(.deleteVPS(id)) }
                        .disabled(!canChange(sub))
                    Button("手动检查库存") { approval = model.prepareWatch(.checkVPS(plan: sub.planCode, subsidiary: config.ovhSubsidiary)) }
                        .disabled(!canChange(sub) || !QueueAction.allowsID(sub.planCode) || VPSConfig.region(config.ovhSubsidiary) == nil)
                } else { Text("当前列表中没有此订阅") }
            }
            if let sub = model.vpsSubscriptions.value?.first(where: { $0.id == id }) {
                Section("最近监控状态") {
                    if sub.lastStatus.isEmpty { Text("暂无库存记录").foregroundStyle(.secondary) }
                    ForEach(sub.lastStatus.keys.sorted(), id: \.self) { key in
                        LabeledContent(key, value: sub.lastStatus[key] ?? "—")
                    }
                }
                VPSCheckRows(model: model, plan: sub.planCode, subsidiary: sub.config.ovhSubsidiary)
                SnapshotSection(title: "库存变化历史", data: model.vpsHistories[id] ?? .init(), loading: model.isRefreshing) { rows in
                    if rows.isEmpty { Text("没有历史记录").foregroundStyle(.secondary) }
                    ForEach(Array(rows.enumerated()), id: \.offset) { row in
                        let event = row.element
                        VStack(alignment: .leading) {
                            Text("\(event.datacenter) · \(event.oldStatus.map { "\($0) → " } ?? "")\(event.status)")
                            Text("\(event.timestamp) · \(event.changeType)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Button("刷新历史") { Task { await model.refresh(.vpsHistory(id)) } }
                    .disabled(!QueueAction.allowsID(id) || model.isRefreshing || model.isMutating)
            }
        }
        .navigationTitle("VPS 订阅详情")
        .panelRefresh(model, .vps)
        .watchConfirmation(model, $approval)
        .task(id: id) { if QueueAction.allowsID(id) { await model.refreshWatchOnEntry(.vpsHistory(id)) } }
    }

    private func canChange(_ sub: VPSSubscription) -> Bool {
        model.canManageWatch && model.vpsSubscriptions.error == nil && QueueAction.allowsID(sub.id)
    }
}

@MainActor
private struct VPSCheckRows: View {
    @ObservedObject var model: DashboardModel
    let plan: String
    let subsidiary: String

    var body: some View {
        if model.vpsCheckPlan == plan && model.vpsCheckSubsidiary == subsidiary {
            SnapshotSection(title: "手动检查结果 · \(subsidiary)", data: model.vpsCheck, loading: model.isChangingWatch) { result in
                if result.data.datacenters.isEmpty { Text("未返回机房库存") }
                ForEach(Array(result.data.datacenters.enumerated()), id: \.offset) { row in
                    let site = row.element
                    VStack(alignment: .leading) {
                        Text(site.code ?? site.datacenter ?? site.name ?? "未知机房").font(.headline)
                        LabeledContent("库存", value: site.status ?? "未知")
                        if let linux = site.linuxStatus { LabeledContent("Linux", value: linux) }
                        if let windows = site.windowsStatus { LabeledContent("Windows", value: windows) }
                        if let days = site.daysBeforeDelivery, days > 0 { LabeledContent("交付", value: "\(days) 天") }
                    }
                }
            }
        }
    }
}

@MainActor
private struct VPSEditor: View {
    @ObservedObject var model: DashboardModel
    let subscription: VPSSubscription?
    @Environment(\.dismiss) private var dismiss
    @State private var plan: String
    @State private var config: VPSConfig
    @State private var approval: DashboardModel.WatchApproval?
    @State private var rejected = false

    init(model: DashboardModel, subscription: VPSSubscription?) {
        self.model = model
        self.subscription = subscription
        _plan = State(initialValue: subscription?.planCode ?? "")
        _config = State(initialValue: subscription?.config ?? VPSConfig(ovhSubsidiary: "IE"))
    }

    private var catalog: DashboardSection<[VPSModel]> { model.vpsCatalogs[config.ovhSubsidiary] ?? .init() }
    private var selected: VPSModel? { catalog.value?.first(where: { $0.planCode == plan }) }
    private var sites: [String] { Set((selected?.datacenters ?? []) + config.datacenters).sorted() }
    private var images: [String] { Set((selected?.osChoices ?? []) + [config.os]).subtracting([""]).sorted() }
    private var accounts: [PanelAccount] {
        (model.accounts.value ?? []).filter { VPSConfig.region($0.zone.uppercased()) == VPSConfig.region(config.ovhSubsidiary) }
    }
    private var payload: VPSConfig {
        var result = config
        if !result.autoOrder {
            result.autoOrderAccountId = ""; result.autoPay = false; result.os = ""; result.quantity = 1
        }
        return result
    }

    var body: some View {
        NavigationStack {
            Form {
                WatchFeedback(model: model)
                Section("站点与机型") {
                    Picker("OVH 子公司", selection: $config.ovhSubsidiary) {
                        if VPSConfig.region(config.ovhSubsidiary) == nil { Text("请选择").tag(config.ovhSubsidiary) }
                        ForEach(VPSConfig.subsidiaries, id: \.self) { Text($0).tag($0) }
                    }
                    if let subscription { LabeledContent("机型（不可更换）", value: subscription.planCode) }
                    else {
                        Picker("机型", selection: $plan) {
                            Text("请选择").tag("")
                            ForEach(catalog.value ?? []) { item in Text("\(item.name) · \(item.planCode)").tag(item.planCode) }
                        }
                    }
                    if let selected {
                        LabeledContent("系列", value: selected.generation)
                        if let location = selected.location { LabeledContent("地区", value: location) }
                        if let price = selected.price { LabeledContent("目录价格", value: price) }
                    }
                    if let error = catalog.error { Notice(text: error.message) }
                    else if catalog.value?.isEmpty == true { Text("目录没有返回机型") }
                    Button("刷新机型目录") { Task { await model.refresh(.vpsModels(config.ovhSubsidiary)) } }
                        .disabled(VPSConfig.region(config.ovhSubsidiary) == nil || model.isRefreshing || model.isMutating)
                    Button("手动检查库存") { approval = model.prepareWatch(.checkVPS(plan: plan, subsidiary: config.ovhSubsidiary)) }
                        .disabled(!model.canManageWatch || !QueueAction.allowsID(plan) || VPSConfig.region(config.ovhSubsidiary) == nil)
                }
                VPSCheckRows(model: model, plan: plan, subsidiary: config.ovhSubsidiary)
                Section("监控与通知") {
                    if subscription == nil { Text("添加订阅需要面板已配置可用的 Telegram 或 Webhook 通知。").font(.footnote) }
                    Text(config.datacenters.isEmpty ? "监控所有机房" : "监控所选机房")
                    ForEach(sites, id: \.self) { site in
                        Toggle(site, isOn: Binding(get: { config.datacenters.contains(site) }, set: { enabled in
                            config.datacenters.removeAll { $0 == site }
                            if enabled { config.datacenters.append(site); config.datacenters.sort() }
                        }))
                    }
                    Toggle("监控 Linux", isOn: $config.monitorLinux)
                    Toggle("监控 Windows", isOn: $config.monitorWindows)
                    Toggle("到货通知", isOn: $config.notifyAvailable)
                    Toggle("缺货通知", isOn: $config.notifyUnavailable)
                }
                Section("下单设置") {
                    TextField("购买时长（例如 P1M）", text: $config.duration).autocorrectionDisabled()
                    Toggle("自动下单", isOn: $config.autoOrder)
                    if config.autoOrder {
                        if let error = model.accounts.error { Notice(text: error.message) }
                        Picker("同区域下单账户", selection: $config.autoOrderAccountId) {
                            Text("请选择").tag("")
                            if !config.autoOrderAccountId.isEmpty && !accounts.contains(where: { $0.id == config.autoOrderAccountId }) {
                                Text("不可用 · \(config.autoOrderAccountId)").tag(config.autoOrderAccountId)
                            }
                            ForEach(accounts) { Text($0.label).tag($0.id) }
                        }
                        Button("刷新账户") { Task { await model.refresh(.accounts) } }.disabled(model.isRefreshing || model.isMutating)
                        Stepper("数量：\(config.quantity)", value: $config.quantity, in: 1...20)
                        Picker("系统镜像", selection: $config.os) {
                            Text("OVH 默认").tag("")
                            ForEach(images, id: \.self) { Text($0).tag($0) }
                        }
                        Toggle("自动付款", isOn: $config.autoPay)
                    }
                    if rejected { Notice(text: "无法确认此配置。请核对是否有重复订阅、账户区域或过期列表，并刷新后重试。") }
                    Button("核对并保存") {
                        approval = model.prepareWatch(.saveVPS(id: subscription?.id, plan: plan, config: payload))
                        rejected = approval == nil
                    }
                    .disabled(!model.canManageWatch || !payload.valid || !QueueAction.allowsID(plan) ||
                              (subscription == nil && (catalog.error != nil || selected == nil)) ||
                              (payload.autoOrder && (!accounts.contains(where: { $0.id == payload.autoOrderAccountId }) || model.accounts.error != nil)))
                }
            }
            .navigationTitle(subscription == nil ? "添加 VPS 订阅" : "编辑 VPS 订阅")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() }.disabled(model.isChangingWatch) } }
            .onChange(of: config.ovhSubsidiary) { _ in
                if subscription == nil { plan = "" }
                config.datacenters = []; config.os = ""; config.autoOrderAccountId = ""; config.autoPay = false
            }
            .onChange(of: plan) { _ in config.datacenters = []; config.os = "" }
            .task(id: config.ovhSubsidiary) {
                let subsidiary = config.ovhSubsidiary
                if VPSConfig.region(subsidiary) != nil { await model.refreshWatchOnEntry(.vpsModels(subsidiary)) }
            }
            .task(id: config.autoOrder) {
                if config.autoOrder && model.accounts.value == nil { await model.refreshWatchOnEntry(.accounts) }
            }
            .watchConfirmation(model, $approval) { item in
                if case .saveVPS = item.change { dismiss() }
            }
        }.interactiveDismissDisabled(model.isChangingWatch)
    }
}

private struct VPSConfigRows: View {
    let plan: String
    let config: VPSConfig
    var body: some View {
        LabeledContent("机型", value: plan)
        LabeledContent("OVH 子公司", value: config.ovhSubsidiary.isEmpty ? "未指定" : config.ovhSubsidiary)
        LabeledContent("机房", value: config.datacenters.isEmpty ? "全部" : config.datacenters.joined(separator: " · "))
        LabeledContent("监控 Linux / Windows", value: "\(flag(config.monitorLinux)) / \(flag(config.monitorWindows))")
        LabeledContent("到货 / 缺货通知", value: "\(flag(config.notifyAvailable)) / \(flag(config.notifyUnavailable))")
        LabeledContent("购买时长", value: config.duration)
        LabeledContent("自动下单", value: flag(config.autoOrder))
        if config.autoOrder || !config.autoOrderAccountId.isEmpty {
            LabeledContent("账户 ID", value: config.autoOrderAccountId.isEmpty ? "未设置" : config.autoOrderAccountId)
        }
        if config.autoOrder {
            LabeledContent("数量", value: config.quantity.formatted())
            LabeledContent("系统镜像", value: config.os.isEmpty ? "OVH 默认" : config.os)
            LabeledContent("自动付款", value: flag(config.autoPay))
        }
    }
    private func flag(_ enabled: Bool) -> String { enabled ? "开" : "关" }
}

@MainActor
private struct WatchFeedback: View {
    @ObservedObject var model: DashboardModel
    var logs = false
    var body: some View {
        if model.isChangingWatch && logs == model.watchNoticeIsLogs { ProgressView("正在处理…") }
        if logs == model.watchNoticeIsLogs, let notice = model.watchNotice {
            switch notice {
            case .saved: Text("面板已确认操作。")
            case .retired: Notice(text: "已添加订阅，但当前子公司已停售此机型。")
            case .uncertain(let error): Notice(text: "未能确认操作。\(error.message) 请刷新核对后再决定是否重试。")
            }
        }
    }
}

private extension WatchChange {
    var explanation: String {
        switch self {
        case .clearLogs: "删除面板中的全部日志，而非仅当前筛选结果。服务端可能会记录清空操作并继续写入新日志。"
        case .clearVPS: "删除全部 VPS 订阅及其历史，并停止 VPS 监控。不会撤销已下订单。"
        case .deleteVPS(let id): "删除订阅 \(id) 及其历史。若是最后一项，VPS 监控会停止。不会撤销已下订单。"
        case .vpsRunning(true): "启动 VPS 库存监控需要可用的通知通道。已有自动下单配置可能产生真实订单或扣款。"
        case .vpsRunning(false): "停止 VPS 监控。不会撤销已下订单。"
        case .vpsInterval(let seconds): "将 VPS 检查间隔设为 \(seconds) 秒。"
        case .saveVPS(let id, _, _): id == nil
            ? "新增订阅会自动启动已停止的 VPS 监控。已有或新配置的自动下单规则可能产生真实订单；自动付款关闭不阻止下单。"
            : "保存会更改监控及下单策略。切换子公司会重置最近库存状态，但保留历史。开启自动下单可能产生真实订单，即使不自动付款。"
        case .checkVPS(let plan, let subsidiary): "由面板向 OVH 查询 \(plan)（\(subsidiary)）库存并记录日志，不会创建订阅或下单。"
        }
    }
}

private extension View {
    @MainActor
    func watchConfirmation(_ model: DashboardModel, _ item: Binding<DashboardModel.WatchApproval?>,
                           onComplete: @escaping (DashboardModel.WatchApproval) -> Void = { _ in }) -> some View {
        sheet(item: item) { approval in
            NavigationStack {
                List {
                    Section { Text(approval.change.explanation) }
                    if case .saveVPS(let id, let plan, let config) = approval.change {
                        Section("将提交的配置") {
                            if let id { LabeledContent("订阅 ID", value: id) }
                            VPSConfigRows(plan: plan, config: config)
                        }
                    }
                }
                .navigationTitle("确认操作")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { model.cancelWatch(approval); item.wrappedValue = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("确认") {
                            item.wrappedValue = nil
                            Task {
                                if await model.confirmWatch(approval) { onComplete(approval) }
                            }
                        }.disabled(model.watchApproval?.id != approval.id || !model.canManageWatch)
                    }
                }
            }.interactiveDismissDisabled()
        }
    }

    func panelNumberInput() -> some View {
#if os(iOS)
        keyboardType(.numberPad)
#else
        self
#endif
    }
}

import SwiftUI

@MainActor
struct QueueScreen: View {
    @ObservedObject var model: DashboardModel
    let goHome: () -> Void
    @State private var filter: QueueStatusFilter = .all
    @State private var search = ""
    @State private var dcFacet: Set<String> = []
    @State private var accFacet: Set<String> = []
    @State private var grouped = true

    var body: some View {
        List {
            if model.access != .ready { AccessRow(goHome: goHome) }
            else {
                Section {
                    NavigationLink("创建抢购任务") { QueueCreateScreen(model: model) }
                    NavigationLink("OVH 订单") { OrdersScreen(model: model) }
                    NavigationLink("抢购历史") { PurchaseHistoryScreen(model: model) }
                    NavigationLink("最近记录轮次") { QueueTimingsScreen(model: model) }
                }
                QueueFeedback(model: model)
                if model.history.error != nil {
                    Text("未能刷新抢购历史，暂不显示待付款订单。").font(.footnote).foregroundStyle(.secondary)
                } else if let history = model.history.value {
                    UnpaidSection(model: model, history: history)
                }
                SnapshotSection(title: "任务", data: model.queue, loading: model.isRefreshing) { tasks in
                    QueueOverviewRow(tasks: tasks, updatedAt: model.queue.updatedAt)
                    filterBar(tasks)
                    let visible = QueueInspection.filter(tasks, query: search, status: filter,
                                                         datacenters: dcFacet, accounts: accFacet)
                    if visible.isEmpty {
                        Text(tasks.isEmpty ? "没有队列任务" : "此筛选下没有任务").foregroundStyle(.secondary)
                    } else if grouped {
                        let fullCounts = Dictionary(grouping: tasks, by: QueueInspection.bundleKey).mapValues(\.count)
                        ForEach(QueueInspection.groups(visible)) { group in
                            DisclosureGroup {
                                ForEach(group.tasks) { task in taskRow(task) }
                            } label: {
                                QueueGroupLabel(group: group, accountName: accountName(group.accountId),
                                                isSubset: (fullCounts[group.id] ?? group.total) > group.total)
                            }
                        }
                    } else {
                        ForEach(visible) { task in taskRow(task) }
                    }
                }
            }
        }
        .navigationTitle("队列")
        .searchable(text: $search, prompt: "搜索机型、机房、账户或任务")
        .panelRefresh(model, .queue)
        .task(id: model.sessionID) { await model.refreshOnEntry(.history) }
    }

    @ViewBuilder private func filterBar(_ tasks: [QueueTask]) -> some View {
        let scoped = tasks.filter { filter.includes($0.status) }
        let facets = QueueInspection.facets(scoped, selectedDatacenters: dcFacet, selectedAccounts: accFacet)
        Picker("筛选", selection: $filter) {
            ForEach(QueueStatusFilter.allCases) { Text($0.rawValue).tag($0) }
        }
        HStack(spacing: 12) {
            Menu {
                ForEach(facets.datacenters) { option in
                    Button {
                        dcFacet = toggled(option.value, in: dcFacet)
                    } label: {
                        Label("\(option.value.isEmpty ? "未知机房" : option.value)（\(option.count)）",
                              systemImage: dcFacet.contains(option.value) ? "checkmark.circle.fill" : "circle")
                    }
                }
            } label: {
                Label(dcFacet.isEmpty ? "机房" : "机房 \(dcFacet.count)", systemImage: "building.2")
            }
            Menu {
                ForEach(facets.accounts) { option in
                    Button {
                        accFacet = toggled(option.value, in: accFacet)
                    } label: {
                        Label("\(accountName(option.value))（\(option.count)）",
                              systemImage: accFacet.contains(option.value) ? "checkmark.circle.fill" : "circle")
                    }
                }
            } label: {
                Label(accFacet.isEmpty ? "账户" : "账户 \(accFacet.count)", systemImage: "person.crop.circle")
            }
            Spacer()
            Toggle("分组", isOn: $grouped).labelsHidden().accessibilityLabel("按设置分组显示")
        }
        .font(.subheadline)
        if !dcFacet.isEmpty || !accFacet.isEmpty || !search.isEmpty {
            Button("清除筛选") {
                dcFacet = []
                accFacet = []
                search = ""
            }.font(.footnote)
        }
    }

    private func toggled(_ value: String, in set: Set<String>) -> Set<String> {
        var next = set
        if next.contains(value) { next.remove(value) } else { next.insert(value) }
        return next
    }

    private func accountName(_ id: String) -> String {
        guard !id.isEmpty else { return "未知账户" }
        return model.accounts.value?.first(where: { $0.id == id })?.name ?? id
    }

    private func taskRow(_ task: QueueTask) -> some View {
        NavigationLink(value: QueueRoute(taskID: task.id)) {
            VStack(alignment: .leading, spacing: 4) {
                Text(task.title).font(.headline)
                Text("\(task.datacenter) · \(task.statusLabel) · 已检查 \(task.retryCount) 次")
                    .font(.caption).foregroundStyle(.secondary)
                if let timing = model.timings.value?.timing(for: task) {
                    Label("最近记录轮次 \(timing.outcomeLabel) · \(QueueInspection.formatMs(timing.totalMs))", systemImage: "timer")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 3)
        }
    }
}

@MainActor
private struct QueueOverviewRow: View {
    let tasks: [QueueTask]
    let updatedAt: Date?

    var body: some View {
        let live = tasks.filter { $0.status == "running" || $0.status == "pending" }
        let attempts = tasks.reduce(0) { $0 + $1.retryCount }
        let ordered = tasks.filter { $0.status == "completed" }.count
        let paused = tasks.filter { $0.status == "paused" }.count
        VStack(alignment: .leading, spacing: 6) {
            Text(live.isEmpty ? "当前没有进行中的任务"
                              : "正在抢 \(QueueInspection.countOrders(live)) 单 · \(live.count) 个任务")
                .font(.subheadline.bold())
            HStack(spacing: 18) {
                stat("尝试", attempts)
                stat("已下单", ordered)
                stat("已暂停", paused)
            }
            if let updatedAt {
                Text("更新于 \(updatedAt.formatted(date: .omitted, time: .standard))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 2)
    }

    private func stat(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value.formatted()).font(.headline).monospacedDigit()
        }
    }
}

@MainActor
private struct QueueGroupLabel: View {
    let group: QueueGroup
    let accountName: String
    let isSubset: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(group.title).font(.headline).lineLimit(1)
                if group.total > 1 {
                    Text("×\(group.total)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(isSubset ? "筛选子集 · \(group.statusLabel)" : group.statusLabel).font(.caption)
            }
            Text(group.datacenters.map { $0.count > 1 ? "\($0.code) ×\($0.count)" : $0.code }
                .joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text(accountName).lineLimit(1)
                Text("\(group.orderedCount)/\(group.total) 已下单")
                if let limit = group.groupLimit { Text("共享上限 \(limit)") }
            }.font(.caption2).foregroundStyle(.secondary)
        }.padding(.vertical, 2)
    }
}

@MainActor
private struct UnpaidSection: View {
    @ObservedObject var model: DashboardModel
    let history: [PurchaseRecord]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let orders = QueueInspection.unpaidOrders(history, now: context.date)
            if let first = orders.first {
                Section {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("\(first.planCode) · \(first.datacenter.uppercased()) 历史记录显示待付款",
                              systemImage: "clock")
                            .font(.subheadline)
                        HStack(spacing: 10) {
                            if let amount = first.amount {
                                Text("\(amount.formatted()) \(first.currency ?? "")")
                                    .font(.headline).monospacedDigit()
                            }
                            let remaining = countdown(first.deadline, now: context.date)
                            Text(first.isDeadlineEstimated ? "预计剩余 \(remaining)" : "剩余 \(remaining)")
                                .font(.caption)
                                .foregroundStyle(first.deadline.timeIntervalSince(context.date) < 86_400 ? Color.red : Color.secondary)
                        }
                        Text("订单 #\(String(first.orderId)) · \(first.accountId)").font(.caption2).foregroundStyle(.secondary)
                    }.padding(.vertical, 2)
                    if orders.count > 1 { Text("另有 \(orders.count - 1) 单记录为待付款").font(.footnote) }
                    NavigationLink("在抢购历史中查看") { PurchaseHistoryScreen(model: model) }
                } header: { Text("历史待付款") } footer: {
                    Text("仅依据面板记录，未实时核对 OVH。预计截止不代表实际付款期限；请在 OVH 核对订单状态和期限。原生不提供付款操作。")
                }
            }
        }
    }

    private func countdown(_ deadline: Date, now: Date) -> String {
        let seconds = max(0, Int(deadline.timeIntervalSince(now)))
        let days = seconds / 86_400, hours = (seconds % 86_400) / 3_600, minutes = (seconds % 3_600) / 60
        if days > 0 { return "\(days) 天 \(hours) 小时" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        return "\(minutes) 分"
    }
}

@MainActor
struct QueueTimingsScreen: View {
    @ObservedObject var model: DashboardModel

    var body: some View {
        List {
            SnapshotSection(title: "最近记录轮次 · 链路耗时", data: model.timings, loading: model.isReadingTimings) { timings in
                if timings.isEmpty { Text("服务端还没有耗时数据。").foregroundStyle(.secondary) }
                ForEach(timings.orderedEntries) { entry in
                    DisclosureGroup {
                        TimingDetail(timing: entry.timing)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            if entry.isComposite {
                                Text("未归属任务 · 旧版链路诊断").font(.caption).foregroundStyle(.secondary)
                            }
                            Text(entry.key).font(.subheadline).lineLimit(1)
                            HStack(spacing: 8) {
                                Text(entry.timing.outcomeLabel)
                                Text(QueueInspection.formatMs(entry.timing.totalMs))
                                if !entry.timing.at.isEmpty { Text(entry.timing.at) }
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("最近记录轮次")
        .task { await model.readTimings() }
        .refreshable { await model.readTimings() }
        .toolbar {
            Button { Task { await model.readTimings() } } label: {
                if model.isReadingTimings { ProgressView().accessibilityLabel("正在读取耗时") }
                else { Label("刷新", systemImage: "arrow.clockwise") }
            }.disabled(model.isReadingTimings || model.isMutating)
        }
    }
}

@MainActor
private struct TimingDetail: View {
    let timing: QueueTiming

    var body: some View {
        Text("此数据来自最近记录轮次，不代表当前任务配置。")
            .font(.caption).foregroundStyle(.secondary)
        LabeledContent("记录结论", value: timing.outcomeLabel)
        LabeledContent("总耗时", value: QueueInspection.formatMs(timing.totalMs))
        if !timing.at.isEmpty { LabeledContent("记录时间", value: timing.at) }
        if timing.phases.isEmpty {
            Text("这次没有阶段数据。").font(.caption).foregroundStyle(.secondary)
        } else {
            let slowest = max(1, timing.phases.map(\.ms).max() ?? 0)
            ForEach(timing.phases.indices, id: \.self) { index in
                let phase = timing.phases[index]
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(phase.name)
                        Spacer()
                        Text(QueueInspection.formatMs(phase.ms)).monospacedDigit().foregroundStyle(.secondary)
                    }.font(.caption)
                    GeometryReader { geometry in
                        Capsule()
                            .fill(phase.ms == slowest ? Color.accentColor : Color.secondary.opacity(0.45))
                            .frame(width: max(2, geometry.size.width * CGFloat(phase.ms) / CGFloat(slowest)), height: 4)
                    }.frame(height: 4)
                }
            }
        }
        if let dispatch = timing.dispatch {
            LabeledContent("派发", value: "\(dispatch.detectionToWriteUs) µs · \(dispatch.connectionReused ? "复用连接" : "新建连接") · \(dispatch.prewarmed ? "购物车已预热" : "冷启动")")
        }
        if let stats = timing.dispatchStats {
            LabeledContent("历史派发分位", value: "p50 \(stats.p50Us) µs · p99 \(stats.p99Us) µs · \(stats.samples) 次")
        }
    }
}

@MainActor
private struct OrdersScreen: View {
    @ObservedObject var model: DashboardModel
    @State private var accountID: String
    @State private var search = ""
    @State private var status = ""

    init(model: DashboardModel, initialAccountID: String = "") {
        _model = ObservedObject(wrappedValue: model)
        _accountID = State(initialValue: initialAccountID)
    }

    var body: some View {
        List {
            SnapshotSection(title: "订单账户", data: model.accounts, loading: model.isRefreshing) { accounts in
                Picker("账户", selection: $accountID) {
                    Text("请选择").tag("")
                    ForEach(accounts) { Text($0.label).tag($0.id) }
                }
            }
            if !accountID.isEmpty, model.accounts.error == nil, model.ordersAccountID == accountID {
                SnapshotSection(title: "近期订单", data: model.orders, loading: model.isReadingOrders) { orders in
                    if orders.partialFailures > 0 { Notice(text: "有 \(orders.partialFailures) 条订单明细未能加载。") }
                    Picker("状态", selection: $status) {
                        Text("全部").tag("")
                        ForEach(Set(orders.items.compactMap(\.orderStatus)).subtracting([""]).union(status.isEmpty ? [] : [status]).sorted(), id: \.self) {
                            Text($0).tag($0)
                        }
                    }
                    let visible = orders.items.filter {
                        (status.isEmpty || $0.orderStatus == status) && (search.isEmpty || String($0.orderId).contains(search))
                    }
                    if visible.isEmpty { Text("没有符合条件的订单") }
                    ForEach(visible) { order in
                        DisclosureGroup("订单 #\(order.orderId) · \(order.orderStatus ?? "未知")") {
                            LabeledContent("订单日期", value: order.date)
                            LabeledContent("含税金额", value: order.priceWithTax?.text ?? "–")
                            if let date = order.expirationDate { LabeledContent("付款截止", value: date) }
                            if let date = order.retractionDate { LabeledContent("撤销期截止", value: date) }
                        }
                    }
                }
            }
        }
        .navigationTitle("OVH 订单")
        .searchable(text: $search, prompt: "搜索订单号")
        .task { await model.refresh(.accounts) }
        .task(id: accountID) { if !accountID.isEmpty { await model.readOrders(accountID: accountID) } }
        .refreshable { await reload() }
        .toolbar {
            Button { Task { await reload() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                .disabled(model.isRefreshing || model.isReadingOrders || model.isMutating)
        }
    }

    private func reload() async {
        if accountID.isEmpty || model.accounts.error != nil { await model.refresh(.accounts) }
        if !accountID.isEmpty { await model.readOrders(accountID: accountID) }
    }
}

@MainActor
private struct PurchaseHistoryScreen: View {
    @ObservedObject var model: DashboardModel
    @State private var search = ""
    @State private var status = ""

    var body: some View {
        List {
            SnapshotSection(title: "抢购历史", data: model.history, loading: model.isRefreshing) { history in
                Picker("结果", selection: $status) {
                    Text("全部").tag("")
                    Text("成功").tag("success")
                    Text("失败").tag("failed")
                    Text("结果不确定").tag("uncertain")
                }
                let visible = history.filter { item in
                    (status.isEmpty || status == item.status) && (search.isEmpty ||
                      [item.planCode, item.datacenter, item.orderId ?? "", item.accountId].contains { $0.localizedCaseInsensitiveContains(search) })
                }
                if visible.isEmpty { Text("没有符合条件的记录") }
                ForEach(visible) { item in
                    DisclosureGroup("\(item.planCode) · \(item.datacenter) · \(item.status)") {
                        LabeledContent("抢购时间", value: item.purchaseTime)
                        LabeledContent("账户", value: item.accountId)
                        if let id = item.taskId, !id.isEmpty { LabeledContent("任务 ID", value: id) }
                        if let id = item.orderId, !id.isEmpty { LabeledContent("订单号", value: id) }
                        if let status = item.orderStatus { LabeledContent("OVH 订单状态", value: status) }
                        if let amount = item.price?.withTax { LabeledContent("含税金额", value: "\(amount.formatted()) \(item.price?.currencyCode ?? "")") }
                        if let duration = item.duration { LabeledContent("购买期限", value: duration) }
                        if let attempts = item.attemptCount { LabeledContent("尝试次数", value: String(attempts)) }
                        if let options = item.options, !options.isEmpty { LabeledContent("选配", value: options.joined(separator: ", ")) }
                        if let expiry = item.expirationTime { LabeledContent("付款截止", value: expiry) }
                    }
                }
            }
        }
        .navigationTitle("抢购历史")
        .searchable(text: $search, prompt: "搜索机型、机房、账户或订单")
        .task(id: model.sessionID) { await model.refreshOnEntry(.history) }
        .panelRefresh(model, .history)
    }
}

@MainActor
struct QueueCreateScreen: View {
    @ObservedObject var model: DashboardModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: QueueDraft
    @State private var approval: DashboardModel.CreationApproval?
    @State private var sent = false
    private let fromStock: Bool

    init(model: DashboardModel, stockPlan: Plan? = nil, site: Plan.Site? = nil) {
        self.model = model
        fromStock = stockPlan != nil
        _draft = State(initialValue: stockPlan.map { QueueDraft(stockPlan: $0, site: site) } ?? QueueDraft())
    }

    var body: some View {
        Form {
            QueueFeedback(model: model)
            if !sent {
                if fromStock {
                    Section {
                        Notice(text: "机型和所选机房来自库存目录，仅用于填表。请核对下单账户、区域和配置；库存显示不保证所选账户可订。")
                    }
                }
                SnapshotSection(title: "下单账户（必选）", data: model.accounts, loading: model.isRefreshing) { accounts in
                    if accounts.isEmpty { Text("面板没有配置 OVH 下单账户。") }
                    ForEach(accounts) { account in
                        Toggle(account.label, isOn: Binding(get: { draft.accountIDs.contains(account.id) }, set: { selected in
                            if selected { draft.accountIDs.insert(account.id) }
                            else { draft.accountIDs.remove(account.id) }
                        }))
                    }
                }
                Section("任务配置") {
                    TextField("机型代码", text: $draft.planCode)
                    TextField("机房代码（逗号分隔）", text: $draft.datacenters)
                    TextField("数量（1–20）", text: $draft.quantity)
                    Picker("数量范围", selection: $draft.mode) {
                        Text("每机房").tag(QueueDraft.Mode.perDatacenter)
                        Text("所有机房合计").tag(QueueDraft.Mode.total)
                    }
                    TextField("购买期限，例如 P1M", text: $draft.duration)
                    TextField("选配代码（逗号分隔，可选）", text: $draft.options)
                    TextField("重试秒数（留空使用面板默认值）", text: $draft.retryInterval)
                    TextField("优惠码（可选）", text: $draft.coupon)
                    Toggle("使用默认方式自动付款", isOn: $draft.autoPay)
                }
                Section {
                    Button("审核任务") {
                        if let payload = draft.payload { approval = model.prepareCreation(payload) }
                    }
                    .panelPrimaryAction()
                    .disabled(!model.canCreateQueue || draft.payload == nil)
                } footer: {
                    Text("需选账户并填写机型和机房；不允许重复机房或选配。每次最多创建 60 条队列任务。")
                }
            } else {
                Button("完成") { dismiss() }.disabled(model.isChangingQueue)
            }
        }
        .navigationTitle("创建抢购任务")
        .task { await model.refresh(.creation) }
        .panelRefresh(model, .creation)
        .sheet(item: $approval) { item in
            NavigationStack {
                Form {
                    Section("真实下单风险") {
                        Notice(text: "确认后会立即启动真实抢购任务，库存符合时可能立即向 OVH 下单并产生费用。关闭自动付款不代表不会下单。")
                    }
                    Section("核对提交内容") {
                        ForEach(item.payload.account_ids, id: \.self) { id in
                            Text(model.accounts.value?.first(where: { $0.id == id })?.label ?? id)
                        }
                        LabeledContent("机型", value: item.payload.planCode)
                        LabeledContent("机房", value: item.payload.datacenters.joined(separator: ", "))
                        LabeledContent("数量范围", value: item.payload.purchaseMode == "total" ? "所有机房合计" : "每机房")
                        LabeledContent("购买数量上限", value: String(item.payload.orderLimit))
                        LabeledContent("队列任务数", value: String(item.payload.count))
                        LabeledContent("期限", value: item.payload.duration)
                        LabeledContent("选配", value: item.payload.options.isEmpty ? "默认" : item.payload.options.joined(separator: ", "))
                        LabeledContent("重试间隔", value: item.payload.retryInterval.map { "\($0) 秒" } ?? "面板默认")
                        LabeledContent("优惠码", value: item.payload.coupon ?? "无")
                        LabeledContent("自动付款", value: item.payload.autoPay ? "开启" : "关闭")
                    }
                    Button("确认创建并启动真实抢购", role: .destructive) {
                        sent = true
                        approval = nil
                        Task { await model.confirmCreation(item) }
                    }.disabled(!model.canCreateQueue)
                }
                .navigationTitle("确认抢购任务")
                .interactiveDismissDisabled()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { model.cancelCreation(item); approval = nil }
                    }
                }
            }
        }
    }
}

@MainActor
struct QueueDetail: View {
    @ObservedObject var model: DashboardModel
    let taskID: String
    @State private var seconds = ""
    @State private var approval: DashboardModel.QueueApproval?
    @State private var showingConfirmation = false

    var body: some View {
        List {
            QueueFeedback(model: model)
            SnapshotSection(title: "任务", data: model.queue, loading: model.isRefreshing || model.isChangingQueue) { tasks in
                if let task = tasks.first(where: { $0.id == taskID }) { taskFields(task) }
                else { Text("此任务已不在当前队列中。") }
            }
            if let task = model.queue.value?.first(where: { $0.id == taskID }) {
                controls(task)
                timing(task)
                orderLinks(task)
            }
        }
        .navigationTitle("任务详情")
        .panelRefresh(model, .queue)
        .task { if model.timings.value == nil { await model.readTimings() } }
        .confirmationDialog("确认任务操作", isPresented: $showingConfirmation, titleVisibility: .visible, presenting: approval) { item in
            Button(item.action.title, role: item.action == .delete ? .destructive : nil) {
                Task { await model.confirm(item) }
            }
            Button("取消", role: .cancel) { model.cancel(item) }
        } message: { item in
            Text("\(item.task.title) · \(item.task.datacenter)\n任务：\(item.task.id)\n\(item.action.warning)")
        }
    }

    @ViewBuilder private func taskFields(_ task: QueueTask) -> some View {
        LabeledContent("机型", value: task.title)
        LabeledContent("代码", value: task.planCode)
        LabeledContent("机房", value: task.datacenter)
        LabeledContent("状态", value: task.statusLabel)
        LabeledContent("任务 ID", value: task.id)
        if let account = task.accountId, !account.isEmpty { LabeledContent("账户 ID", value: account) }
        if let interval = task.retryInterval { LabeledContent("重试间隔", value: "\(interval) 秒") }
        LabeledContent("检查次数", value: task.retryCount.formatted())
        LabeledContent("提交失败", value: (task.failureCount ?? 0).formatted())
        LabeledContent("自动付款", value: task.autoPay == true ? "开启" : "关闭")
        if let duration = task.duration, !duration.isEmpty { LabeledContent("购买期限", value: duration) }
        if let order = task.orderId, !order.isEmpty { LabeledContent("订单 ID", value: order) }
        if let options = task.options, !options.isEmpty { LabeledContent("选配", value: options.joined(separator: " · ")) }
        if let reason = task.stopReason, !reason.isEmpty { LabeledContent("停止原因", value: reason) }
        if let updated = task.updatedAt, !updated.isEmpty { LabeledContent("服务端更新", value: updated) }
    }

    @ViewBuilder private func timing(_ task: QueueTask) -> some View {
        SnapshotSection(title: "最近记录轮次耗时", data: model.timings, loading: model.isReadingTimings) { timings in
            if let timing = timings.timing(for: task) { TimingDetail(timing: timing) }
            else { Text("没有与此任务 ID 精确匹配的耗时记录。").foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private func orderLinks(_ task: QueueTask) -> some View {
        if let order = task.orderId, !order.isEmpty {
            Section {
                if let account = task.accountId, !account.isEmpty {
                    NavigationLink("在 OVH 订单中查看") { OrdersScreen(model: model, initialAccountID: account) }
                }
                NavigationLink("在抢购历史中查看") { PurchaseHistoryScreen(model: model) }
            } header: { Text("订单 #\(order)") } footer: {
                Text("只读入口：打开账户订单列表或本机抢购历史。原生不提供付款、余额支付或订单跟踪写入。")
            }
        }
    }

    private func controls(_ task: QueueTask) -> some View {
        Section {
            if QueueAction.pause.allowed(for: task) { Button("暂停任务") { stage(.pause) } }
            if QueueAction.resume.allowed(for: task) { Button("恢复任务") { stage(.resume) } }
            if ["running", "pending", "paused"].contains(task.status) {
                TextField("新重试间隔（秒）", text: $seconds)
#if os(iOS)
                    .keyboardType(.numberPad)
#endif
                let interval = Int(seconds.trimmingCharacters(in: .whitespacesAndNewlines)).map(QueueAction.interval)
                Button("更改重试间隔") {
                    if let interval { stage(interval) }
                }.disabled(interval?.allowed(for: task) != true)
                if !seconds.isEmpty && interval?.allowed(for: task) != true {
                    Text("请输入不同于当前值的 1–86,400 整数秒。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if QueueAction.delete.allowed(for: task) { Button("从队列删除", role: .destructive) { stage(.delete) } }
            else { Notice(text: "此任务标识不支持安全修改。") }
        } header: { Text("管理单个任务") } footer: {
            Text(model.canManageQueue ? "每次操作须确认。删除任务不会撤销已经提交的订单。" : "请等待操作完成，或刷新队列获取最新结果后再操作。")
        }
        .disabled(!model.canManageQueue)
    }

    private func stage(_ action: QueueAction) {
        guard let item = model.prepare(action, for: taskID) else { return }
        approval = item
        showingConfirmation = true
    }
}

@MainActor
private struct QueueFeedback: View {
    @ObservedObject var model: DashboardModel
    var body: some View {
        if model.isChangingQueue {
            Section { ProgressView("正在提交并核对队列…") }
        } else if let result = model.queueNotice {
            Section {
                switch result {
                case .saved:
                    if model.queue.error == nil { Label("变更已提交，队列已重新读取。", systemImage: "checkmark.circle") }
                    else { Notice(text: "面板已确认变更，但未能重新读取队列。请刷新核对。") }
                case .created(let count):
                    Label("面板已确认创建 \(count) 个任务。", systemImage: "checkmark.circle")
                    if model.queue.error != nil { Notice(text: "未能重新读取队列。请刷新核对，不要重复创建。") }
                case .uncertain(let error):
                    Notice(text: "未能确认变更成功。\(error.message) 请核对队列，不要直接重试。")
                }
            }
        }
    }
}

extension QueueTask {
    var statusLabel: String {
        switch status {
        case "running": return "运行中"
        case "pending": return "等待中"
        case "paused": return "已暂停"
        case "completed": return "已完成"
        case "failed": return "失败"
        default: return status
        }
    }
}

private extension QueueAction {
    var title: String {
        switch self {
        case .pause: return "确认暂停"
        case .resume: return "确认恢复"
        case .interval: return "确认更改"
        case .delete: return "确认删除"
        }
    }
    var warning: String {
        switch self {
        case .pause: return "暂停服务端任务。已提交的订单不会撤销。"
        case .resume: return "服务端会重新处理此任务，可能自动下单；若任务开启自动付款，也可能扣款。"
        case .interval(let seconds): return "将服务端重试间隔改为 \(seconds) 秒。"
        case .delete: return "从队列移除此任务。已提交的订单不会撤销。"
        }
    }
}

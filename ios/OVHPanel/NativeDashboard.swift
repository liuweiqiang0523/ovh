import SwiftUI

@MainActor
struct NativeDashboard: View {
    @ObservedObject var model: DashboardModel
    let address: URL?
    let editAddress: () -> Void
    let openWeb: () -> Void
    @State private var username = ""
    @State private var passphrase = ""

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 12) {
                        Image("BrandMark")
                            .resizable().scaledToFit().frame(width: 40, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .accessibilityHidden(true)
                        Text("OVH 面板").font(.title2.bold())
                    }
                    Text("库存 · 监控 · 任务").font(.subheadline)
                    if let host = address?.host {
                        Text(host).font(.footnote.monospaced()).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 8)
            } footer: {
                Text("只读概览。刷新不会修改任务或清除服务端缓存。")
            }

            if let error = model.connectionError {
                Section { warning(error.message) }
            }
            switch model.access {
            case .unconfigured:
                Section("连接面板") {
                    Text("填写现有面板的 HTTPS 地址以查看库存和任务。")
                    Button("设置 HTTPS 地址", action: editAddress)
                }
            case .checking:
                Section("连接面板") {
                    if model.connectionError == nil || model.isConnecting {
                        ProgressView("正在检查面板…")
                    } else if let address {
                        Button("重试连接") { Task { await model.connect(PanelAPI(address: address)) } }
                        Button("检查地址", action: editAddress)
                    }
                }
            case .setupRequired:
                Section("需要初始化") {
                    Text(PanelError.setupRequired.message)
                    Button("打开网页控制台", action: openWeb)
                    Button("重新检查") {
                        if let address { Task { await model.connect(PanelAPI(address: address)) } }
                    }
                }
            case .loginRequired:
                Section {
                    TextField("用户名", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("密码", text: $passphrase)
                        .textContentType(.password)
                    Button("登录") { signIn() }
                        .disabled(model.isConnecting || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passphrase.isEmpty)
                    if model.isConnecting { ProgressView("正在登录…") }
                } header: {
                    Text("登录面板")
                } footer: {
                    Text("使用现有面板账号。原生会话只保留在内存中，与网页登录分开。")
                }
            case .ready:
                monitorSection
                subscriptionSection
                taskSection
                stockSection
            }
        }
        .navigationTitle("概览")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if model.access == .ready {
                    Button { Task { await model.refresh() } } label: {
                        if model.isRefreshing { ProgressView().accessibilityLabel("正在刷新") }
                        else { Label("刷新", systemImage: "arrow.clockwise") }
                    }
                    .disabled(model.isRefreshing)
                }
            }
        }
        .refreshable { await model.refresh() }
        .onChange(of: address) { _ in username = ""; passphrase = "" }
    }

    private func signIn() {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = passphrase
        passphrase = ""
        Task { await model.signIn(username: user, password: input) }
    }

    private var monitorSection: some View {
        section("监控状态", data: model.monitor) { status in
            Label(status.running ? "运行中" : "已停止", systemImage: status.running ? "waveform.path" : "stop.circle")
                .font(.headline)
            LabeledContent("订阅数量", value: status.subscriptionsCount.formatted())
            LabeledContent("检查间隔", value: "\(status.checkInterval) 秒")
            if let issues = status.regionIssues, !issues.isEmpty {
                warning("\(issues.count) 项订阅存在区域查询问题。")
            }
        }
    }

    private var subscriptionSection: some View {
        section("监控订阅", data: model.subscriptions) { subscriptions in
            if subscriptions.isEmpty { empty("没有监控订阅") }
            ForEach(subscriptions) { sub in
                VStack(alignment: .leading, spacing: 5) {
                    Text(sub.serverName ?? sub.planCode).font(.headline)
                    Text(sub.planCode).font(.caption.monospaced()).foregroundStyle(.secondary)
                    if sub.paused == true { Label("已暂停", systemImage: "pause.circle").font(.subheadline) }
                    if let sites = sub.datacenters, !sites.isEmpty {
                        Text(sites.joined(separator: " · ")).font(.subheadline)
                    }
                    if let options = sub.options, !options.isEmpty {
                        Text(options.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    }
                    let stock = sub.lastStatus ?? [:]
                    if !stock.isEmpty {
                        DisclosureGroup("最近库存状态") {
                            ForEach(stock.keys.sorted(), id: \.self) { key in
                                LabeledContent(key, value: stock[key] ?? "–").font(.footnote)
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var taskSection: some View {
        section("任务队列", data: model.queue) { tasks in
            if tasks.isEmpty { empty("没有队列任务") }
            ForEach(tasks) { task in
                VStack(alignment: .leading, spacing: 5) {
                    Text(task.planName ?? task.planCode).font(.headline)
                    Text("\(task.datacenter) · \(taskStatus(task.status))").font(.subheadline)
                    Text("检查 \(task.retryCount) 次 · 提交失败 \(task.failureCount ?? 0) 次")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var stockSection: some View {
        section("库存 · 默认账户视图", data: model.catalog) { catalog in
            if catalog.cacheInfo?.usingExpiredCache == true { warning("面板正在返回已过期的库存缓存。") }
            if catalog.servers.isEmpty { empty("目录没有返回机型") }
            ForEach(catalog.servers) { plan in
                DisclosureGroup {
                    let hardware = [plan.cpu, plan.memory, plan.storage].compactMap { $0 }.filter { !$0.isEmpty }
                    if !hardware.isEmpty { Text(hardware.joined(separator: " · ")).font(.footnote) }
                    if plan.datacenters.isEmpty { empty("暂无机房库存数据") }
                    ForEach(Array(plan.datacenters.enumerated()), id: \.offset) { entry in
                        LabeledContent(entry.element.dcName ?? entry.element.datacenter, value: entry.element.availability)
                            .font(.footnote)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(plan.name.isEmpty ? plan.planCode : plan.name).font(.headline)
                        Text("\(plan.planCode) · \(plan.datacenters.count) 个机房")
                            .font(.caption).foregroundStyle(.secondary)
                        if plan.stockStale == true { warning("此机型库存未能更新") }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func section<Value, Content: View>(_ title: String, data: DashboardSection<Value>,
                                              @ViewBuilder content: (Value) -> Content) -> some View {
        Section {
            if let error = data.error {
                warning(data.value == nil ? error.message : "刷新失败，显示上次结果。\(error.message)")
            }
            if let value = data.value { content(value) }
            else if data.error == nil {
                if model.isRefreshing { ProgressView("正在读取…") }
                else { empty("尚未读取，刷新后重试。") }
            }
        } header: {
            Text(title)
        } footer: {
            if let updatedAt = data.updatedAt {
                Text("读取时间：\(updatedAt.formatted(.dateTime.month().day().hour().minute().second()))")
            }
        }
    }

    private func empty(_ text: String) -> some View { Text(text).foregroundStyle(.secondary) }
    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary)
    }

    private func taskStatus(_ status: String) -> String {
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

import SwiftUI

@MainActor
struct ServiceManagementScreen: View {
    @ObservedObject var model: ServiceManagementModel
    @EnvironmentObject private var privacy: NetworkPrivacy
    @State private var search = ""

    var body: some View {
        List {
            SnapshotSection(title: "OVH 账户", data: model.accounts, loading: model.isLoadingAccounts) { accounts in
                let available = accounts.filter { QueueAction.allowsID($0.id) }
                if available.isEmpty { Text("没有可用的 OVH 账户。请在网页控制台配置账户。") }
                else {
                    Menu {
                        ForEach(available) { account in
                            Button {
                                Task { await model.select(accountID: account.id, kind: model.kind) }
                            } label: {
                                if account.id == model.accountID { Label(account.label, systemImage: "checkmark") }
                                else { Text(account.label) }
                            }
                        }
                    } label: {
                        Label(available.first { $0.id == model.accountID }?.label ?? "选择账户", systemImage: "person.crop.circle")
                    }
                    .disabled(model.accounts.error != nil || model.isWriting)
                }
            }
            if let accountID = model.accountID {
                Section {
                    Picker("服务类型", selection: Binding(get: { model.kind }, set: { kind in
                        Task { await model.select(accountID: accountID, kind: kind) }
                    })) {
                        ForEach(ServiceKind.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.accounts.error != nil || model.isWriting)
                }
                SnapshotSection(title: model.kind.title, data: model.services, loading: model.isLoadingList) { rows in
                    if model.aliases.error != nil { Notice(text: "未能刷新面板别名。") }
                    let matching = rows.enumerated().filter { _, row in
                        privacy.matchesService(row, title: model.displayName(row), query: search)
                    }
                    if rows.isEmpty { Text("此账户下没有该类型的服务。") }
                    else if matching.isEmpty { Text("没有匹配的服务。") }
                    ForEach(matching, id: \.element.id) { index, row in
                        if let target = model.target(for: row.id) {
                            NavigationLink(value: target) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(privacy.serviceTitle(model.displayName(row), kind: model.kind, index: index)).font(.headline)
                                    let subtitle = [row.commercialRange ?? row.model, row.datacenter ?? row.zone, row.state]
                                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                                    if !subtitle.isEmpty { Text(subtitle).font(.footnote).foregroundStyle(.secondary) }
                                    if row.error != nil { Notice(text: "部分服务信息未能读取。") }
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("服务器管理")
        .searchable(text: $search, prompt: "搜索服务、机型或机房")
        .task { if model.accounts.value == nil { await model.loadAccounts() } }
        .refreshable { await model.loadAccounts() }
        .toolbar {
            ToolbarItem {
                Button { Task { await model.loadAccounts() } } label: {
                    Label("刷新服务列表", systemImage: "arrow.clockwise")
                }
                .disabled(model.isLoadingAccounts || model.isLoadingList || model.isWriting)
            }
        }
    }
}

@MainActor
struct ServiceManagementDetail: View {
    private enum Page: String, CaseIterable {
        case overview = "概览", network = "网络", operations = "操作", snapshots = "快照", interventions = "维护记录"

        func isAvailable(for kind: ServiceKind) -> Bool {
            switch self {
            case .snapshots: return kind == .vps
            case .interventions: return kind == .dedicated
            default: return true
            }
        }
    }
    @ObservedObject var model: ServiceManagementModel
    let target: ServiceTarget
    @EnvironmentObject private var privacy: NetworkPrivacy
    @Environment(\.scenePhase) private var scenePhase
    @State private var page: Page = .overview
    @State private var presentingPricing = false
    @State private var burstVisit: ServiceManagementModel.BurstVisit?
    @State private var virtualInterfacesVisit: ServiceManagementModel.VirtualInterfacesVisit?
    @State private var vpsOptionsVisit: ServiceManagementModel.VPSOptionsVisit?
    @State private var secondaryDNSVisit: ServiceManagementModel.SecondaryDNSVisit?
    @State private var approval: ServiceManagementModel.Approval?
    @State private var aliasDraft = ""
    @State private var editingAlias = false
    @State private var aliasApproval: ServiceManagementModel.Approval?
    @State private var snapshotApproval: ServiceManagementModel.SnapshotApproval?
    @State private var snapshotDescription = ""
    @State private var revealedReviewID: UUID?

    @State private var rescueApproval: ServiceManagementModel.RescueApproval?
    @State private var rescueBootID: Int64?
    @State private var rescueExitDiskID: Int64?
    @State private var rescueEmail = ""

    private var showingSnapshots: Bool { page == .snapshots && model.selected == target }
    private var showingInterventions: Bool {
        page == .interventions && target.kind == .dedicated && model.selected == target
    }

    private var refreshTitle: String {
        if showingInterventions { return "刷新维护记录" }
        return showingSnapshots ? "刷新快照" : "刷新服务详情"
    }

    private var refreshDisabled: Bool {
        if showingInterventions {
            if case .loading = model.interventionHistory { return true }
            return false
        }
        return model.isWriting || model.isLoadingRescue || (showingSnapshots ? model.isLoadingSnapshot : model.isLoadingManagement || model.isLoadingList)
    }

    var body: some View {
        List {
            if let row = model.summary(target) {
                Section {
                    fact("服务", row.id, sensitive: true)
                    fact("账户", model.accounts.value?.first { $0.id == target.accountID }?.label)
                    if row.error != nil { Notice(text: "列表未能读取该服务的完整信息。") }
                    if model.services.error != nil { Notice(text: "服务列表未刷新，显示上次结果。") }
                }
                management(row)
                Section {
                    Picker("详情", selection: $page) {
                        ForEach(Page.allCases.filter { $0.isAvailable(for: target.kind) }, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                switch page {
                case .overview: overview(row)
                case .network: network(row)
                case .operations: operations(row)
                case .snapshots: if showingSnapshots { snapshots }
                case .interventions: if showingInterventions { interventions }
                }
            } else { Notice(text: "此服务不在当前账户的列表中。") }
        }
        .navigationTitle(privacy.serviceTitle(model.summary(target).map(model.displayName) ?? target.kind.title, kind: target.kind))
        .task(id: target) { await model.open(target) }
        .task(id: showingSnapshots) {
            if showingSnapshots { await refreshSnapshots() }
        }
        .task(id: showingInterventions) {
            if showingInterventions { await model.loadInterventions(target) }
        }
        .onDisappear { dismissApproval(); model.close(target) }
        .onChange(of: privacy.hidden) { _ in
            dismissApproval()
            editingAlias = false
            aliasDraft = ""
        }
        .onChange(of: page) { newPage in
            if newPage != .snapshots {
                if revealedReviewID == snapshotApproval?.id { revealedReviewID = nil }
                model.invalidateSnapshotReview()
                snapshotApproval = nil
            }
            if newPage != .operations {
                if revealedReviewID == rescueApproval?.id { revealedReviewID = nil }
                model.invalidateRescueReview()
                rescueApproval = nil
            }
            if newPage != .interventions { model.clearInterventions(for: target) }
        }
        .onChange(of: scenePhase) { phase in if phase != .active { dismissApproval() } }
        .refreshable { await refreshPage() }
        .toolbar {
            ToolbarItem {
                Button { Task { await refreshPage() } } label: {
                    Label(refreshTitle, systemImage: "arrow.clockwise")
                }
                .disabled(refreshDisabled)
            }
        }
        .sheet(isPresented: $presentingPricing) { pricingPreview }
        .onChange(of: presentingPricing) { presented in
            if !presented { model.clearRenewalPricing(for: target) }
        }
        .sheet(item: burstPresentation) { visit in
            burstDetail(visit)
                .onDisappear { dismissBurst(visit) }
        }
        .sheet(item: virtualInterfacesPresentation) { visit in
            virtualInterfacesDetail(visit)
                .onDisappear { dismissVirtualInterfaces(visit) }
        }
        .sheet(item: secondaryDNSPresentation) { visit in
            secondaryDNSDetail(visit)
                .onDisappear { dismissSecondaryDNS(visit) }
        }
        .sheet(item: vpsOptionsPresentation) { visit in
            vpsOptionsDetail(visit)
                .onDisappear { dismissVPSOptions(visit) }
        }
        .onChange(of: model.selected) { selected in
            if selected != target {
                presentingPricing = false
                if let visit = burstVisit { dismissBurst(visit) }
                if let visit = virtualInterfacesVisit { dismissVirtualInterfaces(visit) }
                if let visit = secondaryDNSVisit { dismissSecondaryDNS(visit) }
                if let visit = vpsOptionsVisit { dismissVPSOptions(visit) }
            }
        }
        .sheet(isPresented: $editingAlias, onDismiss: cancelAliasApproval) {
            NavigationStack {
                Form {
                    Section {
                        TextField("别名", text: $aliasDraft).disabled(aliasApproval != nil)
                        Text("留空可清除别名。最多 64 个字符，不会修改主机名。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let reviewed = aliasApproval {
                        confirmation(reviewed, fromAlias: true)
                    } else {
                        let action = ServiceAction.alias(aliasDraft.trimmingCharacters(in: .whitespacesAndNewlines))
                        Button("查看变更") { aliasApproval = model.prepare(action) }
                            .disabled(model.selected != target || scenePhase != .active || !model.allows(action))
                        if let reason = model.unavailableReason(action) { actionHint(reason) }
                    }
                }
                .navigationTitle("编辑面板别名")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("关闭") { editingAlias = false } }
                }
            }
        }
        .sheet(item: $approval) { reviewed in
            NavigationStack {
                Form { confirmation(reviewed, fromAlias: false) }
                .navigationTitle(reviewed.action.title)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消", action: dismissApproval) }
                }
            }
            .interactiveDismissDisabled()
        }
        .sheet(item: $rescueApproval) { reviewed in
            rescueReview(reviewed)
                .interactiveDismissDisabled()
        }
        .sheet(item: $snapshotApproval) { reviewed in
            snapshotReview(reviewed)
                .interactiveDismissDisabled()
        }
    }

    private var burstPresentation: Binding<ServiceManagementModel.BurstVisit?> {
        let presentedVisit = burstVisit
        return Binding(get: { burstVisit }, set: { item in
            if item == nil, let presentedVisit { dismissBurst(presentedVisit) }
        })
    }

    private func dismissBurst(_ visit: ServiceManagementModel.BurstVisit) {
        model.endBurst(visit)
        if burstVisit == visit { burstVisit = nil }
    }

    private func burstDetail(_ visit: ServiceManagementModel.BurstVisit) -> some View {
        NavigationStack {
            List {
                if let state = model.burstState(for: visit) {
                    switch state {
                    case .idle, .loading:
                        ProgressView("正在读取 Burst…")
                    case .failed(let error):
                        Notice(text: "无法读取 Burst。\(error.message)")
                    case .loaded(let burst):
                        LabeledContent("状态") {
                            switch burst.status {
                            case .active: Text("已启用")
                            case .inactive: Text("未启用")
                            case .locked: Text("未启用（已锁定）")
                            case .unknown: Text("未知")
                            case .unsupported: Text("此服务器不支持 Burst")
                            }
                        }
                        if let capacity = burst.capacity {
                            LabeledContent("突发带宽", value: "\(capacity.value.formatted()) \(capacity.unit)")
                        }
                    }
                    Notice(text: "面板未提供 Burst 变更的计费规则，无法确认是否产生费用，因此本应用不提供启用或停用操作。")
                }
            }
            .navigationTitle("Burst · 只读")
            .task { await model.loadBurst(visit) }
            .refreshable { await model.loadBurst(visit) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismissBurst(visit) }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") { Task { await model.loadBurst(visit) } }
                }
            }
        }
    }

    private var virtualInterfacesPresentation: Binding<ServiceManagementModel.VirtualInterfacesVisit?> {
        let presentedVisit = virtualInterfacesVisit
        return Binding(get: { virtualInterfacesVisit }, set: { item in
            if item == nil, let presentedVisit { dismissVirtualInterfaces(presentedVisit) }
        })
    }

    private func dismissVirtualInterfaces(_ visit: ServiceManagementModel.VirtualInterfacesVisit) {
        model.endVirtualInterfaces(visit)
        if virtualInterfacesVisit == visit { virtualInterfacesVisit = nil }
    }

    private func virtualInterfacesDetail(_ visit: ServiceManagementModel.VirtualInterfacesVisit) -> some View {
        NavigationStack {
            List {
                if let state = model.virtualInterfacesState(for: visit) {
                    switch state {
                    case .idle, .loading:
                        ProgressView("正在读取虚拟网络接口…")
                    case .failed(let error):
                        Notice(text: "无法读取虚拟网络接口。\(error.message)")
                        Button("重试") { Task { await model.loadVirtualInterfaces(visit) } }
                    case .loaded(let inventory):
                        if inventory.failedCount > 0 {
                            Notice(text: "\(inventory.failedCount) 个接口的详情未能读取；已列出的接口仍会显示。")
                        }
                        if inventory.ids.isEmpty {
                            Text("OVH 未列出虚拟网络接口。")
                        } else {
                            ForEach(inventory.ids.indices, id: \.self) { index in
                                fact("接口 \(index + 1)", inventory.identifier(at: index, privacy: privacy))
                            }
                        }
                    }
                }
            }
            .navigationTitle("虚拟网络接口 · 只读")
            .task { await model.loadVirtualInterfaces(visit) }
            .refreshable { await model.loadVirtualInterfaces(visit) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismissVirtualInterfaces(visit) }
                }
            }
        }
    }

    private var vpsOptionsPresentation: Binding<ServiceManagementModel.VPSOptionsVisit?> {
        let presentedVisit = vpsOptionsVisit
        return Binding(get: { vpsOptionsVisit }, set: { item in
            if item == nil, let presentedVisit { dismissVPSOptions(presentedVisit) }
        })
    }

    private func dismissVPSOptions(_ visit: ServiceManagementModel.VPSOptionsVisit) {
        model.endVPSOptions(visit)
        if vpsOptionsVisit == visit { vpsOptionsVisit = nil }
    }

    private func vpsOptionsDetail(_ visit: ServiceManagementModel.VPSOptionsVisit) -> some View {
        NavigationStack {
            List {
                if let state = model.vpsOptionsState(for: visit) {
                    Section {
                        switch state {
                        case .idle, .loading:
                            ProgressView("正在读取 VPS 附加选项…")
                        case .failed(let error):
                            Notice(text: error.message)
                            Button("重试") { Task { await model.loadVPSOptions(visit) } }
                        case .loaded(let options):
                            if options.rows.isEmpty { Text("此 VPS 未返回附加选项。") }
                            if options.hasUnknownDetails {
                                Notice(text: "部分选项的状态或管理接口信息未知。选项仍列在下方。")
                            }
                            ForEach(Array(options.rows.enumerated()), id: \.offset) { index, row in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: "\(index + 1). \(row.displayOption(privacy))").font(.headline)
                                    LabeledContent("状态", value: row.displayState(privacy) ?? "未知")
                                    if row.manageEndpointsAvailable == false {
                                        Notice(text: row.isUSRestriction ? "此选项在美区没有专用管理接口。" : "面板报告此选项没有专用管理接口。")
                                    } else if row.manageEndpointsAvailable == nil {
                                        Text("管理接口：未知").font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    } footer: {
                        Text("此处仅查看选项，不能购买、退订或修改设置。退订请前往 OVHcloud 控制台。")
                    }
                }
            }
            .navigationTitle("VPS 附加选项")
            .task { await model.loadVPSOptions(visit) }
            .refreshable { await model.loadVPSOptions(visit) }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismissVPSOptions(visit) }
                }
            }
        }
    }

    private var secondaryDNSPresentation: Binding<ServiceManagementModel.SecondaryDNSVisit?> {
        let presentedVisit = secondaryDNSVisit
        return Binding(get: { secondaryDNSVisit }, set: { item in
            // SwiftUI writes nil on interactive dismissal. Only end this presentation.
            if item == nil, let presentedVisit { dismissSecondaryDNS(presentedVisit) }
        })
    }

    private func dismissSecondaryDNS(_ visit: ServiceManagementModel.SecondaryDNSVisit) {
        model.endSecondaryDNS(visit)
        if secondaryDNSVisit == visit { secondaryDNSVisit = nil }
    }

    private func secondaryDNSDetail(_ visit: ServiceManagementModel.SecondaryDNSVisit) -> some View {
        NavigationStack {
            List {
                if let state = model.secondaryDNSState(for: visit) {
                    switch state {
                    case .idle, .loading:
                        ProgressView("正在读取辅助 DNS…")
                    case .failed(let error):
                        Notice(text: "无法读取辅助 DNS。\(error.message)")
                        Button("重试") { Task { await model.loadSecondaryDNS(visit) } }
                    case .loaded(let dns):
                        if dns.failedCount > 0 {
                            Notice(text: "\(dns.failedCount) 个域名的详情未能读取；下方仍显示已列出的域名。")
                        } else if dns.domains.isEmpty {
                            Text("未列出辅助 DNS 域名。")
                        }
                        ForEach(Array(dns.domains.enumerated()), id: \.offset) { _, domain in
                            VStack(alignment: .leading, spacing: 4) {
                                fact("域名", domain.domain, sensitive: true)
                                if domain.detailFailed {
                                    Text("详情读取失败").font(.footnote).foregroundStyle(.secondary)
                                } else {
                                    fact("辅助 DNS 服务器", domain.dns, sensitive: true)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("辅助 DNS · 只读")
            .task { await model.loadSecondaryDNS(visit) }
            .refreshable { await model.loadSecondaryDNS(visit) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        dismissSecondaryDNS(visit)
                    }
                }
            }
        }
    }

    private var pricingPreview: some View {
        NavigationStack {
            List {
                if model.selected == target, target.kind == .dedicated, model.summary(target) != nil {
                    Section {
                        fact("服务", target.name, sensitive: true)
                        fact("账户", model.accounts.value?.first { $0.id == target.accountID }?.label ?? target.accountID)
                        Notice(text: "仅供参考，不是账单或可下单报价；不会续费、下单或修改账单设置。")
                    }
                    switch model.renewalPricing {
                    case .idle, .loading:
                        ProgressView("正在读取价格…")
                    case .failed(let error):
                        Notice(text: "无法读取价格。\(error.message)")
                        Button("重试") { Task { await model.loadRenewalPricing(target) } }
                    case .loaded(let price):
                        pricingQuotes(price)
                    }
                } else {
                    Notice(text: "服务或账户已切换，价格预览不可用。")
                }
            }
            .navigationTitle("续费价格预览")
            .task { await model.loadRenewalPricing(target) }
            .refreshable { await model.loadRenewalPricing(target) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        model.clearRenewalPricing(for: target)
                        presentingPricing = false
                    }
                }
            }
        }
    }

    @ViewBuilder private func pricingQuotes(_ price: ServiceRenewalPricing) -> some View {
        Section("续费 · 未税") {
            if !price.planCode.isEmpty { fact("套餐代码", price.planCode, sensitive: true) }
            switch price.renewal {
            case .unavailable: Text("未提供续费价格。")
            case .unreadable: Notice(text: "续费价格数据不完整或无效。")
            case .quoted(let quote):
                fact(quote.partial ? "部分合计（估算）" : "面板返回的合计", priceAmount(quote.amount, quote.currency))
                fact("主服务", priceAmount(quote.base, quote.currency))
                fact("计入的付费选项", quote.options.formatted())
                let duration = quote.duration
                let standardDuration = duration.range(of: #"^P[0-9]+[YMWD]$"#, options: .regularExpression) != nil
                fact("周期（OVH duration）", duration.isEmpty ? "未提供" : duration,
                     sensitive: !duration.isEmpty && !standardDuration)
                fact("间隔（OVH interval）", quote.interval > 0 ? String(quote.interval) : "0（未指定）")
                if quote.partial { Notice(text: "部分选项未被计入，不代表全部续费费用。") }
                else { Text("仅包含面板可计入的选项，不保证覆盖全部账单项目。").font(.footnote) }
            }
        }
        Section("安装费 · 公开目录参考") {
            switch price.installation {
            case .unavailable: Text("未提供目录安装费。")
            case .unreadable: Notice(text: "目录安装费数据不完整或无效。")
            case .unconfirmedZero:
                Notice(text: "无法确认安装费。面板可能未匹配到目录价格，不能据此判断免安装费。")
            case .quoted(let quote):
                fact(quote.partial ? "部分安装费（未税）" : "目录安装费（未税）", priceAmount(quote.amount, quote.currency))
                fact("目录税额", priceAmount(quote.tax, quote.currency))
                if quote.partial { Notice(text: "部分选项未能读取，目录安装费可能不完整。") }
                Text("目录可能来自缓存，并可能漏计未匹配的选项；不代表该服务曾支付的安装费。")
                    .font(.footnote)
            }
        }
    }

    private func priceAmount(_ amount: Decimal, _ currency: String) -> String {
        "\(amount.formatted(.number.precision(.fractionLength(2)))) \(currency)"
    }

    private func refreshPage() async {
        if showingInterventions { await model.loadInterventions(target) }
        else if showingSnapshots { await refreshSnapshots() }
        else { await model.refresh(target) }
    }

    private var interventions: some View {
        Section {
            switch model.interventionHistory {
            case .idle, .loading:
                ProgressView("正在读取维护记录…")
            case .failed(let error):
                Notice(text: "无法读取维护记录。\(error.message)")
                Button("重试") { Task { await model.loadInterventions(target) } }
            case .loaded(let history):
                if let failed = history.failed {
                    Notice(text: "部分维护记录未能读取，列表可能不完整。")
                    Text("未能读取 \(failed) 条记录。").font(.footnote)
                } else if history.interventions.isEmpty {
                    Text("暂无维护记录。")
                }
                ForEach(Array(history.interventions.prefix(20).enumerated()), id: \.offset) { _, record in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(privacy.identifier(record.displayID.map { "#\($0)" }) ?? "维护记录").font(.headline)
                        // The panel forwards vendor detail objects; none of these strings is sanitized.
                        if let type = record.type, !type.isEmpty { fact("类型", type, sensitive: true) }
                        if let status = record.status, !status.isEmpty { fact("状态", status, sensitive: true) }
                        if let description = record.description, !description.isEmpty {
                            Text(privacy.hidden ? "已隐藏描述" : description)
                        }
                        if let date = record.expectedEndDate, !date.isEmpty { fact("预计结束时间", date, sensitive: true) }
                    }
                }
                if history.interventions.count > 20 {
                    Text("仅显示返回的前 20 条记录。").font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: { Text("维护记录 · 只读") }
    }

    private func refreshSnapshots() async {
        async let backup: Void = model.loadAutomatedBackup(target)
        await model.loadSnapshots(target)
        await backup
    }

    @ViewBuilder private var snapshots: some View {
        Section {
            if model.isWriting { ProgressView("正在核对或提交操作…") }
            if let notice = model.snapshotReceiptNotice(for: target) ?? model.snapshotNotice {
                switch notice {
                case .accepted(let action, let taskID):
                    Text("\(action.title)请求已受理，尚未核实结果。请刷新快照。")
                    if let taskID { fact("OVH 任务", "#\(taskID)") }
                case .changed: Notice(text: "快照已变化，未提交操作。请核对当前快照后重新确认。")
                case .preflightFailed(let error): Notice(text: "无法核对快照，未提交操作。\(error.message)")
                case .uncertain(let error):
                    Notice(text: "未能确认操作结果。\(error.message) 请刷新核对；不要再次提交。若仍无法核实，请在 OVH 控制台或联系管理员核查。")
                case .reconciled(let action, let taskID, let state):
                    Text(state.map { "\(action.title)：已核对 OVH 任务状态（\($0)）。" } ?? "\(action.title)：已核实结果。")
                    if let taskID { fact("OVH 任务", "#\(taskID)") }
                }
            }
            if model.isLoadingSnapshot { ProgressView("正在读取快照…") }
            if let error = model.snapshot.error {
                Notice(text: error == .http(404) ? "此面板的快照接口不可用（HTTP 404）。" : "无法读取快照。\(error.message)")
            } else if let current = model.snapshot.value {
                if let current {
                    fact("快照 ID", current.id)
                    fact("创建时间", current.creationDate)
                    fact("区域", current.region)
                    fact("当前描述", current.description)
                } else { Text("暂无快照。") }
                let disabled = model.snapshotBlocker(for: target) != nil || scenePhase != .active
                TextField(current == nil ? "描述（可选）" : "新描述（留空清除）", text: $snapshotDescription, axis: .vertical)
                    .disabled(disabled)
                    .onAppear { snapshotDescription = current?.description ?? "" }
                    .onChange(of: current) { snapshotDescription = $0?.description ?? "" }
                if let current {
                    snapshotButton(.rename(snapshotDescription), disabled: disabled || snapshotDescription.utf8.elementsEqual((current.description ?? "").utf8))
                } else { snapshotButton(.create(snapshotDescription), disabled: disabled) }
            } else if !model.isLoadingSnapshot { Text("尚未取得快照状态，请手动刷新。") }
            if !model.isLoadingSnapshot, let reason = model.snapshotBlocker(for: target) { actionHint(reason) }
        } header: { Text("VPS 快照") } footer: { Text("免费档通常只保留一个快照。面板无法按快照 ID 原子校验，iOS 不提供删除或回滚。") }
        Section("自动备份 · 只读") {
            if model.isLoadingBackup { ProgressView("正在读取自动备份…") }
            if let error = model.automatedBackup.error {
                Notice(text: error == .http(404) ? "此面板的自动备份接口不可用（HTTP 404）。" : "无法读取自动备份。\(error.message)")
            } else if let info = model.automatedBackup.value {
                if let info {
                    fact("状态", info.state)
                    fact("计划", info.schedule)
                    fact("轮换", String(info.rotation))
                } else { Text("此 VPS 未订阅自动备份，或 OVH 未提供此功能。") }
            }
        }
    }

    private func snapshotButton(_ action: VPSSnapshotAction, disabled: Bool) -> some View {
        Button("\(action.title)…") {
            snapshotApproval = model.prepareSnapshot(action, for: target)
        }
        .disabled(disabled)
    }

    private func snapshotReview(_ reviewed: ServiceManagementModel.SnapshotApproval) -> some View {
        NavigationStack {
            Form {
                Section("操作对象") {
                    fact("账户", "\(reviewed.accountLabel) · \(reviewed.target.accountID)")
                    reviewTarget("VPS", name: reviewed.target.name, id: reviewed.id)
                    if let current = reviewed.snapshot {
                        fact("快照 ID", current.id)
                        fact("创建时间", current.creationDate)
                        fact("当前描述", current.description)
                    } else { Text("当前没有快照。") }
                    if let description = reviewed.action.description {
                        LabeledContent("提交的描述") { Text(verbatim: description.isEmpty ? "（空）" : description) }
                    }
                }
                Section("操作影响") {
                    Text(reviewed.action.effect)
                    Button("确认：\(reviewed.action.title)") {
                        guard scenePhase == .active, canShowReviewTarget(reviewed.id), model.canConfirmSnapshot(reviewed) else { return }
                        revealedReviewID = nil
                        snapshotApproval = nil
                        Task { await model.confirmSnapshot(reviewed) }
                    }
                    .panelPrimaryAction()
                    .disabled(scenePhase != .active || !canShowReviewTarget(reviewed.id) || !model.canConfirmSnapshot(reviewed))
                }
            }
            .navigationTitle(reviewed.action.title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        model.cancelSnapshot(reviewed)
                        snapshotApproval = nil
                    }
                }
            }
        }
    }

    private func dismissApproval() {
        revealedReviewID = nil
        model.invalidateRescueReview()
        rescueApproval = nil
        model.invalidateSnapshotReview()
        snapshotApproval = nil
        if let approval { model.cancel(approval) }
        approval = nil
        cancelAliasApproval()
    }

    private func cancelAliasApproval() {
        if let aliasApproval { model.cancel(aliasApproval) }
        aliasApproval = nil
    }

    @ViewBuilder private func confirmation(_ reviewed: ServiceManagementModel.Approval, fromAlias: Bool) -> some View {
        Section("操作对象") {
            fact("账户", reviewed.accountLabel)
            fact("服务类型", reviewed.target.kind.title)
            reviewTarget("服务", name: reviewed.target.name, id: reviewed.id)
            if let label = reviewed.bootModeLabel { fact("下次启动项", label) }
        }
        Section {
            Text(reviewed.action.effect)
            if !model.canConfirm(reviewed) { actionHint("此确认已失效，请关闭后重新查看操作。") }
            Button("确认：\(reviewed.action.title)") {
                guard scenePhase == .active, canShowReviewTarget(reviewed.id), model.canConfirm(reviewed) else { return }
                if fromAlias {
                    aliasApproval = nil
                    editingAlias = false
                } else { approval = nil }
                Task { await model.confirm(reviewed) }
            }
            .panelPrimaryAction()
            .disabled(scenePhase != .active || !canShowReviewTarget(reviewed.id) || !model.canConfirm(reviewed))
        }
    }

    private func canShowReviewTarget(_ id: UUID) -> Bool {
        !privacy.hidden || revealedReviewID == id
    }

    @ViewBuilder private func reviewTarget(_ label: String, name: String, id: UUID) -> some View {
        fact(label, name, sensitive: !canShowReviewTarget(id))
        if !canShowReviewTarget(id) {
            Button("显示此次操作的目标") { revealedReviewID = id }
            Text("请核对确切的服务标识后再确认。仅在此次确认中显示。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func overview(_ row: ManagedService) -> some View {
        Section("规格与位置") {
            fact("机型", row.commercialRange ?? row.model)
            fact("机房 / 区域", row.datacenter ?? row.zone)
            if target.kind == .dedicated {
                fact("机柜", row.rack, sensitive: true)
                fact("操作系统", row.os)
            } else {
                fact("集群", row.cluster, sensitive: true)
                fact("处理器", positive(row.vcore, "vCPU"))
                fact("内存", positive(row.memoryMB, "MB"))
                fact("磁盘", positive(row.diskGB, "GB"))
            }
        }
        if target.kind == .dedicated {
            SnapshotSection(title: "硬件", data: model.detail.hardware, loading: model.isLoadingDetail) { hardware in
                fact("处理器", hardware.processorName)
                fact("架构", hardware.processorArchitecture)
                fact("处理器数量", positive(hardware.numberOfProcessors, nil))
                fact("每颗 CPU 核心 / 线程", [positive(hardware.coresPerProcessor, nil), positive(hardware.threadsPerProcessor, nil)].map { $0 ?? "—" }.joined(separator: " / "))
                fact("内存", hardware.memorySize?.text)
                fact("主板", hardware.motherboard)
                fact("外形规格", hardware.formFactor)
                ForEach(Array((hardware.diskGroups ?? []).enumerated()), id: \.offset) { index, disk in
                    fact("磁盘组 \(index + 1)", [positive(disk.numberOfDisks, "×"), disk.diskType, disk.diskSize?.text].compactMap { $0 }.joined(separator: " "))
                }
            }
        } else {
            SnapshotSection(title: "操作系统", data: model.detail.os, loading: model.isLoadingDetail) { os in fact("当前镜像", os.currentOS?.name) }
        }
        if target.kind == .dedicated {
            Section("价格") {
                Button {
                    model.clearRenewalPricing(for: target)
                    presentingPricing = true
                } label: {
                    Label("续费价格预览", systemImage: "receipt")
                }
                .disabled(model.selected != target)
            }
        }
        SnapshotSection(title: "账单信息", data: model.detail.billing, loading: model.isLoadingDetail) { billing in
            fact("状态", billing.status)
            fact("开通", billing.creation)
            fact("到期", billing.expiration)
            fact("自动续费", billing.renewalType.map { $0 ? "开启" : "关闭" })
            if billing.terminationStateUnknown == true { Notice(text: "未能验证终止状态。") }
            else if billing.terminationScheduled == true {
                fact("已安排终止", billing.terminationAction)
                fact("终止日期", billing.terminationDate)
            }
        }
    }

    @ViewBuilder private func network(_ row: ManagedService) -> some View {
        if target.kind == .dedicated {
            Section("主网络") {
                fact("主 IP", row.ip, sensitive: true)
                fact("反向 DNS", row.reverse, sensitive: true)
                Button {
                    burstVisit = model.beginBurst(for: target)
                } label: {
                    Label("Burst · 只读", systemImage: "bolt")
                }
                .disabled(model.selected != target || model.services.error != nil)
                Button {
                    secondaryDNSVisit = model.beginSecondaryDNS(for: target)
                } label: {
                    Label("辅助 DNS · 只读", systemImage: "globe")
                }
                .disabled(model.selected != target)
            }
        }
        SnapshotSection(title: "IP 地址", data: model.detail.ips, loading: model.isLoadingDetail) { addresses in
            if addresses.isEmpty { Text("没有返回 IP 地址。") }
            ForEach(Array(addresses.enumerated()), id: \.offset) { _, ip in
                DisclosureGroup(privacy.identifier(ip.address) ?? "—") {
                    fact("类型", ip.type)
                    if target.kind == .vps {
                        fact("版本", ip.version)
                        fact("反向 DNS", ip.reverse, sensitive: true)
                        fact("网关", ip.gateway, sensitive: true)
                        fact("MAC", ip.macAddress, sensitive: true)
                        fact("地区", ip.geolocation)
                    } else {
                        fact("路由目标", ip.routedTo, sensitive: true)
                        if ip.type == "unknown" { Notice(text: "未返回该地址的详细信息。") }
                    }
                }
            }
        }
        if target.kind == .dedicated {
            SnapshotSection(title: "物理网卡", data: model.detail.interfaces, loading: model.isLoadingDetail) { data in
                if let failed = data.failedCount, failed > 0 { Notice(text: "\(failed) 张网卡详情读取失败。") }
                if data.interfaces.isEmpty { Text("未返回网卡信息。") }
                ForEach(Array(data.interfaces.enumerated()), id: \.offset) { _, nic in
                    fact("MAC", nic.mac, sensitive: true)
                    fact("链路类型", nic.linkType)
                    if nic._detailError == nil { fact("虚拟接口", nic.virtualNetworkInterface, sensitive: true) }
                }
            }
            if model.selected == target {
                Section("接口清单") {
                    Button {
                        virtualInterfacesVisit = model.beginVirtualInterfaces(for: target)
                    } label: {
                        Label("虚拟网络接口 · 只读", systemImage: "network")
                    }
                    .disabled(model.services.error != nil)
                }
                networkSpecifications
            }
        }
    }

    private var networkSpecifications: some View {
        Section {
            if model.isLoadingNetwork || (model.isLoadingDetail && model.detail.network.value == nil && model.detail.network.error == nil) {
                ProgressView("正在读取网络规格…")
            }
            if let error = model.detail.network.error {
                let prefix = model.detail.network.value == nil ? "无法读取网络规格。" : "刷新失败，显示上次读取的网络规格。"
                Notice(text: prefix + error.message)
            }
            if let data = model.detail.network.value {
                if data.hasValues { networkFacts(data) }
                else { Text("OVH 未返回可显示的网络规格。") }
            }
            Button {
                Task { await model.refreshNetwork(target) }
            } label: {
                Label("刷新网络规格", systemImage: "arrow.clockwise")
            }
            .disabled(model.isLoadingNetwork || model.isWriting)
        } header: {
            Text("网络规格 · 只读")
        } footer: {
            if let updatedAt = model.detail.network.updatedAt {
                Text("读取时间：\(updatedAt.formatted(.dateTime.month().day().hour().minute().second()))。— 表示未提供或无法读取，不代表无限制或不支持。")
            }
        }
    }

    @ViewBuilder private func networkFacts(_ data: ServiceNetwork) -> some View {
        fact("端口速率", data.connection?.text, sensitive: data.connection?.unitIsPrivate == true)
        fact("带宽类型", data.bandwidth?.type, sensitive: true)
        fact("出站带宽", data.bandwidth?.OvhToInternet?.text, sensitive: data.bandwidth?.OvhToInternet?.unitIsPrivate == true)
        fact("入站带宽", data.bandwidth?.InternetToOvh?.text, sensitive: data.bandwidth?.InternetToOvh?.unitIsPrivate == true)
        fact("OVH 内部带宽", data.bandwidth?.OvhToOvh?.text, sensitive: data.bandwidth?.OvhToOvh?.unitIsPrivate == true)
        routing("IPv4", data.routing?.ipv4)
        routing("IPv6", data.routing?.ipv6)
        fact("交换机", data.switching?.name, sensitive: true)
        DisclosureGroup("流量") {
            fact("入站配额", data.traffic?.inputQuotaSize?.text, sensitive: data.traffic?.inputQuotaSize?.unitIsPrivate == true)
            fact("出站配额", data.traffic?.outputQuotaSize?.text, sensitive: data.traffic?.outputQuotaSize?.unitIsPrivate == true)
            fact("限速状态", data.traffic?.isThrottled.map { $0 ? "已限速" : "未限速" })
            fact("配额重置时间", data.traffic?.resetQuotaDate, sensitive: true)
        }
        DisclosureGroup("OLA") {
            fact("状态", data.ola?.available.map { $0 ? "可用" : "不可用" })
            if let modes = data.ola?.supportedModes, modes.isEmpty {
                fact("支持的模式", "无")
            } else {
                fact("支持的模式", data.ola?.supportedModes?.joined(separator: "、"), sensitive: true)
            }
        }
        DisclosureGroup("vMAC") {
            fact("支持状态", data.vmac?.supported.map { $0 ? "支持" : "不支持" })
            fact("配额", data.vmac?.quota.map { String($0) })
        }
        DisclosureGroup("vRack") {
            fact("类型", data.vrack?.type, sensitive: true)
            fact("带宽", data.vrack?.bandwidth?.text, sensitive: data.vrack?.bandwidth?.unitIsPrivate == true)
        }
    }

    @ViewBuilder private func routing(_ family: String, _ route: ServiceNetwork.Route?) -> some View {
        DisclosureGroup("\(family) 路由") {
            fact("IP", route?.ip, sensitive: true)
            fact("网关", route?.gateway, sensitive: true)
            fact("网段", route?.network, sensitive: true)
        }
    }

    @ViewBuilder private func management(_ row: ManagedService) -> some View {
        Section("管理操作") {
            if model.isWriting { ProgressView("正在提交并核对服务状态…") }
            if let notice = model.notice {
                switch notice {
                case .accepted(let action, let taskID):
                    if action.isPowerAction {
                        Text("\(action.title)请求已受理，不代表完成。请在「操作」中核对任务。")
                        if let taskID { fact("OVH 任务", "#\(taskID)") }
                    } else if case .bootMode = action {
                        Text("已受理下次启动项变更。不会自动重启。请在「操作」中核对启动状态。")
                    } else {
                        Text("\(action.title)请求已受理。请核对刷新后的状态。")
                    }
                case .uncertain(let error):
                    Notice(text: "未能确认结果。\(writeAdvice(error))")
                }
            }
            fact("OVH 状态", row.state)
            if let reason = model.commonUnavailableReason() { actionHint(reason) }
            else if model.isLoadingManagement { ProgressView("正在读取管理状态…") }
            if target.kind == .vps {
                fact("锁定状态", row.lockStatus)
                actionButton(.start)
                actionButton(.stop)
            }
            actionButton(.reboot)
            if target.kind == .dedicated {
                if let enabled = model.detail.monitoring.value { actionButton(.monitoring(!enabled)) }
                else if model.managementReady || model.detail.monitoring.error != nil {
                    actionHint("无法读取 OVH 监控状态，请刷新后再试。")
                }
            }
            if !privacy.hidden {
                Button("编辑面板别名…") {
                    aliasDraft = model.aliases.value?[target.name] ?? ""
                    editingAlias = true
                }
                .disabled(model.selected != target || model.aliasUnavailableReason() != nil)
                if model.commonUnavailableReason() == nil, let reason = model.aliasUnavailableReason() { actionHint(reason) }
            }
        }
    }

    @ViewBuilder private func operations(_ row: ManagedService) -> some View {
        if target.kind == .dedicated {
            rescueSection
            SnapshotSection(title: "电源与启动状态", data: model.detail.boot, loading: model.isLoadingManagement) { boot in
                fact("电源状态", boot.powerState)
                fact("配置的启动模式", boot.bootType)
                fact("启动配置生效状态", boot.effect)
                fact("最近重启任务状态", boot.reboot?.status)
            }
            Section("下次启动项") {
                Button("读取可选启动项") { Task { await model.loadBootModes(target) } }
                    .disabled(model.selected != target || !model.managementReady || model.isLoadingManagement ||
                              model.isLoadingBootModes || model.commonUnavailableReason() != nil)
                Text("更改只影响下次启动。不会自动执行重启或启动救援流程。")
                    .font(.footnote).foregroundStyle(.secondary)
                if model.isLoadingBootModes { ProgressView("正在读取启动项…") }
                if let error = model.detail.bootModes.error { Notice(text: error.message) }
                if let modes = model.detail.bootModes.value {
                    if modes.bootModes.isEmpty { Text("未返回可选启动项。") }
                    ForEach(modes.bootModes) { mode in
                        LabeledContent(mode.title, value: mode.active ? "已配置" : (mode.description ?? ""))
                        if !mode.active { actionButton(.bootMode(mode.id), title: "设为下次启动项 #\(mode.id)…") }
                    }
                }
            }
        } else {
            Section("启动状态") { fact("启动模式", row.netbootMode) }
            Section("附加服务") {
                Button {
                    vpsOptionsVisit = model.beginVPSOptions(for: target)
                } label: {
                    Label("VPS 附加选项 · 只读", systemImage: "list.bullet")
                }
                .disabled(model.selected != target)
            }
        }
        SnapshotSection(title: "最近任务", data: model.detail.tasks, loading: model.isLoadingManagement) { data in
            if let failed = data.failed, failed > 0 { Notice(text: "\(failed) 条任务详情读取失败。") }
            if data.tasks.isEmpty { Text("未返回任务记录。") }
            ForEach(Array(data.tasks.reversed().enumerated()), id: \.offset) { _, task in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(task.operation ?? "任务") · #\(task.identifier)")
                    Text(task.error == nil ? [task.status, task.date].compactMap { $0 }.joined(separator: " · ") : "任务详情读取失败")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var rescueSection: some View {
        Section("救援模式") {
            Button("读取或刷新救援状态") {
                rescueExitDiskID = nil
                Task { await model.loadRescue(target) }
            }
                .disabled(model.selected != target || model.isWriting || model.isLoadingRescue ||
                          model.isLoadingManagement || model.isLoadingList)
            if model.isLoadingRescue { ProgressView("正在核对启动配置和任务…") }
            if let message = model.rescuePreflightMessage { Notice(text: message) }
            if let receipt = model.rescueReceipt(for: target) { rescueReceipt(receipt) }
            if let error = model.rescue.error {
                Notice(text: "无法核对救援状态。\(error.message)")
            } else if let status = model.rescue.value {
                fact("下次启动", "\(status.rescueConfigured ? "救援" : "非救援") · #\(status.currentBoot)")
                Text("这是下次启动配置，不代表当前正在运行的系统。")
                    .font(.footnote).foregroundStyle(.secondary)
                if !status.boots.isEmpty {
                    Picker("救援启动项", selection: $rescueBootID) {
                        Text("请选择").tag(nil as Int64?)
                        ForEach(status.boots) { option in Text(option.title).tag(Optional(option.id)) }
                    }
                    TextField("接收救援密码的邮箱", text: $rescueEmail)
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if let id = rescueBootID {
                        let email = rescueEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                        rescueButton(.enter(bootID: id, email: email))
                        if !ServiceRescueAction.validEmail(email) { actionHint("请输入可接收救援密码的完整邮箱。") }
                    }
                } else { Text("未返回救援启动项。") }
                if status.rescueConfigured {
                    if let error = model.rescueExitCatalog.error {
                        actionHint("无法核对硬盘启动项，不能退出救援。\(error.message)")
                    } else if let catalog = model.rescueExitCatalog.value, !catalog.disks.isEmpty {
                        Picker("退出救援的硬盘启动项", selection: $rescueExitDiskID) {
                            Text("请选择").tag(nil as Int64?)
                            ForEach(catalog.disks) { disk in Text(disk.title).tag(Optional(disk.id)) }
                        }
                        if let id = rescueExitDiskID { rescueButton(.exit(bootID: id)) }
                    } else {
                        actionHint("未读到可核对的硬盘启动项，请刷新。")
                    }
                }
                if let reason = model.rescueBlocker(for: target) { actionHint(reason) }
            }
        }
    }

    @ViewBuilder private func rescueReceipt(_ receipt: ServiceReceipt) -> some View {
        if let state = receipt.terminalState {
            if state == "done" {
                Text("已核对重启任务成功及下次启动配置。未验证当前运行的系统。")
            } else {
                Notice(text: "重启任务未成功（\(state)）。启动项仍可能已改变，请核对。")
            }
        } else if let error = receipt.error {
            switch error {
            case .rescueExitUnavailable, .rescueExitBootWriteFailed, .rescueExitRebootFailed,
                 .rescueExitUntrackable, .rescueExitAlreadyRequested:
                Notice(text: error.message)
            default:
                Notice(text: "未能确认救援结果，启动项仍可能已改变。\(writeAdvice(error))")
            }
        } else if receipt.responded {
            if receipt.taskID != nil {
                Text("\(receipt.operation.title)：已收到重启任务编号，尚未核实任务结果。")
            } else {
                Notice(text: "未收到可追踪的重启任务，重启结果未知。")
            }
        } else { Text("已开始提交救援请求，尚未取得回执。") }
        if let boot = receipt.destinationBoot { fact("回执目标启动项", "#\(boot)") }
        if let taskID = receipt.taskID { fact("OVH 任务", "#\(taskID)") }
        if receipt.responded && receipt.terminalState == nil {
            actionHint("请刷新核对，不要重复提交或手动重启。若仍无法核实，请联系管理员。")
        }
    }

    private func rescueButton(_ action: ServiceRescueAction) -> some View {
        Button("\(action.title)…") { rescueApproval = model.prepareRescue(action, for: target) }
            .disabled(scenePhase != .active || model.rescueDestination(action, for: target) == nil)
    }

    private func rescueReview(_ reviewed: ServiceManagementModel.RescueApproval) -> some View {
        NavigationStack {
            Form {
                Section("操作对象") {
                    fact("账户", "\(reviewed.accountLabel) · \(reviewed.target.accountID)")
                    reviewTarget("独立服务器", name: reviewed.target.name, id: reviewed.id)
                    if let exit = reviewed.exitReview {
                        fact("当前配置的救援启动项", exit.current.title)
                        fact("选择的硬盘启动项", exit.disk.title)
                    } else {
                        fact("核对的当前启动项", "#\(reviewed.status.currentBoot)")
                        fact("目标启动项", "#\(reviewed.destinationBoot)")
                    }
                    if case .enter(_, let email) = reviewed.action { fact("密码收件人", email) }
                }
                Section("操作影响") {
                    Text("面板将修改下次启动项并立即请求重启，服务会中断。即使请求报错，启动项也可能已经修改。请勿同时从其他客户端更改启动配置。")
                    if reviewed.exitReview != nil {
                        Text("仅使用救援退出 v2，不会改用旧接口。核对、写入和重启不是同一个原子操作。")
                        .font(.footnote)
                    }
                    if !model.canConfirmRescue(reviewed) { actionHint("此确认已失效，请关闭后重新核对。") }
                    Button("确认：\(reviewed.action.title)", role: .destructive) {
                        guard scenePhase == .active, canShowReviewTarget(reviewed.id), model.canConfirmRescue(reviewed) else { return }
                        revealedReviewID = nil
                        rescueApproval = nil
                        Task { await model.confirmRescue(reviewed) }
                    }
                    .disabled(scenePhase != .active || !canShowReviewTarget(reviewed.id) || !model.canConfirmRescue(reviewed))
                }
            }
            .navigationTitle(reviewed.action.title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        revealedReviewID = nil
                        model.cancelRescue(reviewed)
                        rescueApproval = nil
                    }
                }
            }
        }
    }

    @ViewBuilder private func actionButton(_ action: ServiceAction, title: String? = nil) -> some View {
        Button(title ?? "\(action.title)…") {
            guard model.selected == target, scenePhase == .active else { return }
            approval = model.prepare(action)
        }
        .disabled(model.selected != target || scenePhase != .active || !model.allows(action))
        if model.commonUnavailableReason() == nil, !model.isLoadingManagement,
           let reason = model.unavailableReason(action) { actionHint(reason) }
    }

    private func writeAdvice(_ error: PanelError) -> String {
        switch error {
        case .http(403): return "请求被拒绝（HTTP 403）。请检查面板和该 OVH 账户的权限，核对状态后再操作。"
        case .http(409): return "请求冲突（HTTP 409）。请核对最近任务，待其结束后刷新。"
        case .rateLimited: return "请求过于频繁。请稍后手动刷新并核对状态，不要重复提交。"
        default: return "请先刷新并核对状态，不要重复提交。\(error.message)"
        }
    }

    private func actionHint(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary)
    }

    private func fact(_ label: String, _ value: String?, sensitive: Bool = false) -> some View {
        let presented = value.flatMap { $0.isEmpty || $0 == "N/A" ? nil : $0 } ?? "—"
        let shown = sensitive ? privacy.identifier(presented == "—" ? nil : presented) ?? "—" : presented
        return LabeledContent(label, value: shown)
    }

    private func positive(_ number: Int?, _ unit: String?) -> String? {
        guard let number, number > 0 else { return nil }
        return unit.map { "\(number) \($0)" } ?? String(number)
    }
}

import SwiftUI

@MainActor
struct SupportScreen: View {
    @ObservedObject var model: SupportModel
    @EnvironmentObject private var privacy: NetworkPrivacy
    @State private var subject = ""
    @State private var status = ""
    @State private var showingDetail = false

    var body: some View {
        List {
            Section {
                Picker("OVH 账户", selection: Binding(get: { model.accountID ?? "" }, set: { account in
                    subject = ""; status = ""
                    Task { await model.select(accountID: account) }
                })) {
                    Text("请选择账户").tag("")
                    ForEach(model.accounts.value ?? []) { account in
                        Text(verbatim: SupportPresentation.text(account.label, hidden: privacy.hidden)).tag(account.id)
                    }
                }
                if let error = model.accounts.error { Text(error.message) }
                Button("刷新账户") { Task { await model.loadAccounts() } }
            }
            if model.accountID != nil {
                Section("筛选") {
                    Picker("状态", selection: $status) {
                        Text("全部").tag(""); Text("打开").tag("open"); Text("已关闭").tag("closed")
                    }
                    TextField("标题（最多 255 字符）", text: $subject)
                    Button("应用筛选") { Task { await model.apply(SupportFilter(status: status, subject: subject)) } }
                        .disabled(!SupportFilter(status: status, subject: subject).valid)
                }
                Section {
                    if model.loadingList { ProgressView("正在读取工单…") }
                    if let error = model.list.error { Text(error.message) }
                    if let list = model.list.value {
                        if list.failedCount > 0 { Text("有 \(list.failedCount) 项详情读取失败；以下不是完整详情。") }
                        if list.items.isEmpty { Text("此页没有工单。") }
                        ForEach(list.items) { ticket in
                            Button {
                                showingDetail = true
                                Task { await model.open(ticket.id) }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: SupportPresentation.text(ticket.subject ?? "工单 \(ticket.ticketNumber ?? ticket.id)", hidden: privacy.hidden))
                                    if ticket.unavailable { Text("详情读取失败，点按重试").font(.caption) }
                                    else { Text(verbatim: SupportPresentation.text(ticket.state, hidden: privacy.hidden)).font(.caption) }
                                }
                            }
                        }
                    }
                    HStack {
                        Button("上一页") { if let previous = model.previousPage { page(previous) } }
                            .disabled(model.previousPage == nil || model.loadingList)
                        Spacer(); Text("第 \(model.filter.page + 1) 页"); Spacer()
                        Button("下一页") { page(model.filter.page + 1) }
                            .disabled(model.list.value?.hasMore != true || model.filter.page >= 100000 || model.loadingList)
                    }
                    .buttonStyle(.borderless)
                    Button("刷新工单") { Task { await model.reload() } }.disabled(model.loadingList)
                }
            }
            Section {
                Text("仅浏览工单和对话。创建、回复、关闭、重开及聊天尚未接管。文字可能包含账户或服务资料；隐私开关只遮盖已知网络标识，不会清理任意敏感内容。")
            }
        }
        .navigationTitle("支持工单")
        .task { await model.enter() }
        .onDisappear { model.leave() }
        .sheet(isPresented: $showingDetail, onDismiss: { model.closeDetail() }) {
            NavigationStack {
                SupportDetailScreen(model: model)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { showingDetail = false } } }
            }
        }
    }
    private func page(_ page: Int) {
        var filter = model.filter; filter.page = page
        Task { await model.apply(filter) }
    }
}

@MainActor
private struct SupportDetailScreen: View {
    @ObservedObject var model: SupportModel
    @EnvironmentObject private var privacy: NetworkPrivacy
    var body: some View {
        List {
            if model.loadingDetail { ProgressView("正在读取对话…") }
            if let error = model.detail.error { Text(error.message) }
            if let detail = model.detail.value {
                Section("工单") {
                    row("标题", detail.ticket.subject)
                    row("状态", detail.ticket.state)
                    row("类别", detail.ticket.category)
                    row("产品", detail.ticket.product)
                    row("服务", privacy.identifier(detail.ticket.serviceName))
                    row("创建", detail.ticket.creationDate)
                    row("更新", detail.ticket.updateDate)
                }
                Section("对话") {
                    if detail.messages.isEmpty { Text("没有消息。") }
                    ForEach(Array(detail.messages.enumerated()), id: \.offset) { _, message in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: SupportPresentation.text(message.from, hidden: privacy.hidden)).font(.caption)
                            Text(verbatim: SupportPresentation.text(message.body, hidden: privacy.hidden))
                            Text(verbatim: SupportPresentation.text(message.creationDate, hidden: privacy.hidden)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if let id = model.selectedID {
                Button("刷新对话") { Task { await model.open(id) } }.disabled(model.loadingDetail)
            }
        }
        .navigationTitle("工单详情 · 只读")
    }
    private func row(_ label: String, _ value: String?) -> some View {
        LabeledContent(label) { Text(verbatim: SupportPresentation.text(value, hidden: privacy.hidden)) }
    }
}

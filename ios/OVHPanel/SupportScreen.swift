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
                                guard let visit = model.beginDetail(ticket.id) else { return }
                                showingDetail = true
                                Task { await model.refreshDetail(visit) }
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
                Text("可浏览工单；仅支持回复协议 v1 的面板可发送回复。创建、关闭、重开及聊天尚未接管。文字可能包含账户或服务资料；隐私开关只遮盖已知网络标识，不会清理任意敏感内容。")
            }
        }
        .navigationTitle("支持工单")
        .task { await model.enter() }
        .onDisappear { model.leave() }
        .sheet(isPresented: $showingDetail, onDismiss: { model.closeDetail() }) {
            NavigationStack {
                SupportDetailScreen(model: model)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("完成") { model.closeDetail(); showingDetail = false }
                                .disabled(model.sendingReply)
                        }
                    }
            }
            .interactiveDismissDisabled(model.sendingReply)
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
                    row("账户 ID", detail.accountId)
                    row("工单号", detail.ticket.ticketNumber.map(String.init))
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
            replySection
            if let visit = model.detailVisit {
                Button("刷新对话（不发送）") { Task { await model.refreshDetail(visit) } }
                    .disabled(model.loadingDetail || model.sendingReply)
            }
        }
        .navigationTitle("工单详情")
    }

    @ViewBuilder
    private var replySection: some View {
        Section("回复工单") {
            if model.sendingReply { ProgressView("正在核对工单或处理提交…") }
            if let error = model.replyError { Text(error.message) }
            if let outcome = model.replyOutcome, !model.sendingReply {
                switch outcome {
                case .submitted(observed: false):
                    Text("面板已确认提交，但无法从对话核实新消息。可结束本次回复，再单独核对新的回复；请勿重复发送。")
                case .submitted(observed: true):
                    Text("面板已确认提交。对话中另有一条正文完全相同的新客户消息，但无法证明它由本次提交产生。")
                case .unconfirmed(observed: false):
                    Text("无法确认提交结果，草稿已保留。可刷新对话或到 OVH 官网核对；在此无法开始新回复，请勿重复发送。")
                case .unconfirmed(observed: true):
                    Text("对话中看到一条正文完全相同的新客户消息，但没有提交回执，无法证明它由本次发送产生。请核对后再结束本次回复。")
                }
                if !model.replyDraft.isEmpty {
                    LabeledContent("保留的草稿") {
                        Text(verbatim: SupportPresentation.text(model.replyDraft, hidden: privacy.hidden))
                            .textSelection(.enabled)
                    }
                }
                if model.canFinishReply {
                    switch outcome {
                    case .submitted:
                        Button("结束本次提交") { model.finishReply() }
                    case .unconfirmed:
                        Button("已核对，结束本次回复") { model.finishReply() }
                    }
                }
            } else if let review = model.replyReview {
                LabeledContent("OVH 账户 ID") { Text(verbatim: review.accountID) }
                LabeledContent("内部工单 ID") { Text(verbatim: String(review.ticketID)) }
                LabeledContent("回复协议") { Text("v1") }
                Text("以下原文将发送给 OVH，不经过隐私遮盖：")
                Text(verbatim: review.body).textSelection(.enabled)
                Text("发送前会复查是否打开，但工单状态仍可能在复查后变化。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("确认发送一次") { Task { await model.submitReply(review) } }
                Button("取消确认", role: .cancel) { model.cancelReply(review) }
            } else if model.canEditReply {
                TextEditor(text: Binding(get: { model.replyDraft }, set: { model.editReply($0) }))
                    .frame(minHeight: 100)
                    .accessibilityLabel("回复内容")
                Text("编辑和核对时会显示原文；建议使用英语。")
                    .font(.caption).foregroundStyle(.secondary)
                if !model.replyDraft.isEmpty && !model.canReviewReply {
                    Text("请输入有效正文；请求不得超过 1 MiB。")
                }
                Button("核对回复原文") { _ = model.reviewReply() }.disabled(!model.canReviewReply)
            } else if !model.loadingDetail, model.detail.value?.replyCapability == nil, model.detail.value != nil {
                Text("未能验证面板的回复协议 v1。仍可浏览和刷新对话，但不能发送回复。")
                if !model.replyDraft.isEmpty {
                    Text(verbatim: SupportPresentation.text(model.replyDraft, hidden: privacy.hidden))
                        .textSelection(.enabled)
                }
            } else if model.detail.value?.ticket.state != "open", model.detail.value != nil {
                Text("仅打开的工单可以回复。")
            }
        }
    }

    private func row(_ label: String, _ value: String?) -> some View {
        LabeledContent(label) { Text(verbatim: SupportPresentation.text(value, hidden: privacy.hidden)) }
    }
}

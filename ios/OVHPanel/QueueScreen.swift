import SwiftUI

@MainActor
struct QueueScreen: View {
    @ObservedObject var model: DashboardModel
    let goHome: () -> Void
    @State private var filter: QueueFilter = .all

    var body: some View {
        List {
            if model.access != .ready { AccessRow(goHome: goHome) }
            else {
                QueueFeedback(model: model)
                SnapshotSection(title: "任务", data: model.queue, loading: model.isRefreshing) { tasks in
                    Picker("筛选", selection: $filter) {
                        ForEach(QueueFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    let visible = tasks.filter { filter.includes($0.status) }
                    if visible.isEmpty { Text(tasks.isEmpty ? "没有队列任务" : "此筛选下没有任务").foregroundStyle(.secondary) }
                    ForEach(visible) { task in
                        NavigationLink(value: QueueRoute(taskID: task.id)) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(task.title).font(.headline)
                                Text("\(task.datacenter) · \(task.statusLabel) · 已检查 \(task.retryCount) 次")
                                    .font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 3)
                        }
                    }
                }
            }
        }
        .navigationTitle("队列")
        .panelRefresh(model, .queue)
    }
}

private enum QueueFilter: String, CaseIterable {
    case all = "全部", active = "进行中", paused = "已暂停", ended = "已结束"
    func includes(_ status: String) -> Bool {
        switch self {
        case .all: return true
        case .active: return status == "running" || status == "pending"
        case .paused: return status == "paused"
        case .ended: return status == "completed" || status == "failed"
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
            }
        }
        .navigationTitle("任务详情")
        .panelRefresh(model, .queue)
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
        if let order = task.orderId, !order.isEmpty { LabeledContent("订单 ID", value: order) }
        if let options = task.options, !options.isEmpty { LabeledContent("选配", value: options.joined(separator: " · ")) }
        if let reason = task.stopReason, !reason.isEmpty { LabeledContent("停止原因", value: reason) }
        if let updated = task.updatedAt, !updated.isEmpty { LabeledContent("服务端更新", value: updated) }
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
                case .uncertain(let error):
                    Notice(text: "未能确认变更成功。\(error.message) 请核对队列，不要直接重试。")
                }
            }
        }
    }
}

private extension QueueTask {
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

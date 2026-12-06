import SwiftUI

@MainActor
struct AccountInventoryScreen: View {
    @ObservedObject var model: AccountInventoryModel
    @EnvironmentObject private var privacy: NetworkPrivacy

    var body: some View {
        List {
            if !model.connected {
                Section {
                    Text("请先在首页连接面板并登录，再查看账户清单。")
                        .foregroundStyle(.secondary)
                }
            } else if let error = model.accounts.error {
                Section {
                    Text(error.message)
                    Button("重试读取") { Task { await model.refresh() } }
                        .disabled(model.isLoading)
                } header: { Text("账户读取失败") } footer: {
                    Text("读取失败不代表没有账户。请勿据此重新添加凭据。")
                }
            } else if let rows = model.accounts.value {
                summary(rows)
                if let error = model.health.error {
                    Section {
                        Text(error.message)
                        Button("重试读取") { Task { await model.refresh() } }
                            .disabled(model.isLoading)
                    } header: { Text("代理健康读取失败") } footer: {
                        Text("以下账户的健康状态未知，不代表正常。")
                    }
                }
                if model.isLoading { Section { ProgressView("正在刷新账户…") } }
                ForEach(rows) { account in
                    accountSection(account)
                }
                Section {
                    Button("刷新清单") { Task { await model.refresh() } }
                        .disabled(model.isLoading)
                }
            } else if model.isLoading {
                Section { ProgressView("正在读取账户…") }
            } else {
                Section { Button("读取清单") { Task { await model.refresh() } } }
            }

            Section {
                Text("只读清单：不会创建、编辑、删除或验证账户，也不会更改默认账户、代理、指纹或测试出口。凭据仅显示面板报告的存在状态，不显示掩码或明文。")
                    .font(.footnote)
            }
        }
        .navigationTitle("账户与出口 · 只读")
        .task { await model.enter() }
        .onDisappear { model.leave() }
    }

    private func summary(_ rows: [InventoryAccount]) -> some View {
        let defaultAccount = rows.first { $0.isDefault == true }
        let markerUnknown = rows.contains { $0.isDefault == nil }
        let notReported = rows.filter { $0.egress == .noReadableProxy }.count
        let unreadable = rows.filter { $0.egress == .unreadableProxy }.count
        let proxy = rows.count - notReported - unreadable
        let missingHealth = rows.filter { model.health.value?.health[$0.id] == nil }.count
        return Section {
            LabeledContent("账户", value: "\(rows.count)")
            LabeledContent("默认账户") {
                Text(verbatim: defaultAccount?.displayName ?? (markerUnknown ? "未知（部分数据未提供）" : "未设置"))
            }
            LabeledContent("出口", value: "代理 \(proxy) · 未报告 \(notReported) · 无法解析 \(unreadable)")
            LabeledContent("代理看门狗") {
                if model.health.error != nil { Text("读取失败") }
                else if let health = model.health.value {
                    let tripped = health.health.values.filter(\.tripped).count
                    Text("当前跳闸 \(tripped) · 未知 \(missingHealth)")
                } else { Text("未读取") }
            }
        } header: {
            Text("概览")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("看门狗是面板进程内的当前计数，重启会清零；代理请求恢复成功也会重置失败计数和跳闸状态。这不是连通性测试或任务暂停回执。")
                if !rows.isEmpty && !markerUnknown && defaultAccount == nil {
                    Text("没有账户标记为默认；未指定账户的请求会落到列表第一项。")
                }
            }
        }
    }

    private func accountSection(_ account: InventoryAccount) -> some View {
        let profiles = model.health.value?.profiles
        let health = model.health.value?.health[account.id]
        let marker = account.isDefault == true ? " · 默认" : (account.isDefault == nil ? " · 默认标记未知" : "")
        return Section {
            LabeledContent("子公司", value: account.zone ?? "未知")
            LabeledContent("Endpoint", value: account.endpoint ?? "未知")
            LabeledContent("IAM", value: account.iam ?? "未知")
            LabeledContent("创建时间", value: account.createdAt?.label ?? "未知")
            LabeledContent("凭据", value: account.credentialLabel())
            LabeledContent("出站", value: account.egressLabel(hidden: privacy.hidden))
            LabeledContent("指纹", value: account.fingerprintLabel(profiles: profiles))
            LabeledContent("代理看门狗") {
                Text(AccountHealthPresentation.label(health, readFailed: model.health.error != nil))
            }
            LabeledContent("凭据验证", value: "未记录（面板不保存验证结果）")
        } header: {
            Text(verbatim: account.displayName + marker)
        } footer: {
            if health?.tripped == true {
                Text("看门狗跳闸时会尝试暂停该账户的任务并关闭订阅自动下单。此状态不确认这些操作的结果；代理恢复不会自动恢复任务。")
            }
        }
    }
}

# 幻影狙击手 · iPhone 客户端

使用五个独立的 SwiftUI 导航栈：首页、服务器、库存、队列和监控。设置在首页右上角。支持 iOS 16 或更新版本。没有内嵌网页；仅设置中可手动在系统浏览器打开控制台。关闭 App 不会停止服务端任务或监控。

## 首次使用

1. 在独立的全屏「连接与登录」页填写自己的面板 HTTPS 地址（可含端口和路径，不附带账号、查询参数或片段）。升级保留原有 `panelHTTPSAddress` 地址键和应用标识。地址只存在设备设置中；API 使用地址的同源根路径 `/api/…`。必须使用设备信任的证书；API 不跟随重定向。
2. 若面板启用了登录，在同一页输入面板账号和密码；未登录时不显示业务标签栏。服务端明确关闭认证时直接进入首页；未初始化面板仍通过系统浏览器完成设置。每个新会话从首页开始，设置保留地址变更和退出入口；取消地址编辑不清除会话。原生会话令牌、密码输入及读到的数据不落盘；不恢复浏览器令牌，也不新增 Keychain 或其他凭据存储。退出原生会话、变更地址或结束进程会清除令牌与快照；浏览器会话独立。临时断网、限流或读取解码失败保留已验证会话；仅现有明确失效/初始化响应撤回业务入口。当前原生和服务端用户名密码接口没有验证码或额外 challenge，未新增认证方式。
3. 首页只显示摘要和快捷入口。库存按机型、配置或机房搜索，详情列出硬件和各机房库存；监控展示引擎状态、区域查询问题及订阅详情。进入面板时读取快照，之后可下拉或用工具栏刷新；不轮询。刷新失败保留上次结果与时间，过期库存另有标记。
4. 队列支持筛选、任务详情和新建。新建须明确选择账户、审核参数并确认；任务可能立即向 OVH 下真实订单，关闭自动付款也不会阻止下单。暂停、恢复、修改间隔和删除单任务均需确认。提交后重读队列，不自动重试写入；不确定时先核对。删除不会撤销已下订单。
5. 从队列打开「OVH 订单」和「抢购历史」；目前仅查询，不付款。监控订阅详情支持暂停和恢复，恢复可能触发已配置的自动下单，但不会自动恢复已暂停的队列任务。

6. 打开底部「服务器」，选择 OVH 账户及独立服务器或 VPS，搜索并打开服务详情。可查看规格、IP/网络、计费状态和最近任务。独服支持重启、下次启动方式和 OVH 监控切换，VPS 支持开机、关机及重启；两者都支持编辑面板别名。提交前会显示目标与影响，必须确认。请求受理不等于操作完成；如果结果不明，先核对状态，勿重复提交。VPS 关机不会停止计费。

7. 在「监控」打开「VPS 监控」或「日志」。启动监控或启用自动下单可能产生真实订单；关闭自动付款不会阻止下单。清空日志影响整个面板，而非当前筛选结果。

完整页面及操作对照、剩余缺口见 [原生功能对照表](PARITY.md)。

## API 对照

| 功能 | 面板接口 |
| --- | --- |
| 认证 | `GET /api/auth/status`、`POST /api/auth/login`；使用 `X-Auth-Token` |
| 库存（默认账户） | `GET /api/servers?showApiServers=true` |
| 队列 | `GET /api/queue`、`POST /api/queue`；账户来自 `GET /api/accounts` |
| 订单 / 历史 | `GET /api/ovh/account/orders?account=…`、`GET /api/purchase-history` |
| 暂停 / 恢复 | `PUT /api/queue/:id/status`（`paused` / `running`） |
| 重试间隔 | `PUT /api/queue/:id/interval`（`retryInterval`） |
| 删除单项 | `DELETE /api/queue/:id` |
| 监控 | `GET /api/monitor/status`、`GET /api/monitor/subscriptions`、`POST /api/monitor/subscriptions/:planCode/pause` |

## 本地测试

支持工单可只读浏览。回复仅在当前面板对所选账户与内部工单 ID 返回可验证的 v1 能力时开放；确认后重新核对，只提交一次原文，再只读刷新。旧面板不会收到回复 POST。提交结果不明时请核对对话，不要重复发送；未确认草稿只保留在当前 App 进程。参见 [原生功能对照表](PARITY.md#native-support-reply-v1-local-candidate-release-not-verified)。

在 macOS 上运行 `bash ios/test.sh`。合成夹具不进 App target，测试通过注入传输执行，不连接服务器，也不会执行实际电源操作、修改服务器或下单。覆盖 HTTPS 地址校验、登录与会话、快照解析与恢复、库存搜索与可订判定、队列确认与取消、请求方法与字段、写入后重读、异常响应和会话切换。此脚本不覆盖界面交互、设备证书、签名或安装；完整 iOS 构建需 Xcode 和 iOS SDK。

## 下载与安装

- 在 GitHub Actions 找到 `ios-ipa` 分支的 **iOS unsigned IPA** 成功记录，登录 GitHub 下载 **OVHPanel-unsigned-arm64** Artifact，解压后取 `OVHPanel-unsigned-arm64.ipa`。Artifact 保留 30 天；可用 `shasum -a 256 -c OVHPanel-unsigned-arm64.ipa.sha256` 校验。
- **构建不需要 Apple 证书或描述文件，不等于普通 iPhone 能直接安装。** IPA 面向 arm64 真机且未签名。需要先在可信的本地签名工具中用自己的 Apple 开发签名及匹配的描述文件签名后安装；开发签名通常需要在 iPhone 上启用「开发者模式」。也可以使用 AltStore Classic 等在自己的电脑上以 Apple 账号重签并侧载（免费账号通常需每 7 天续签）。不要把面板凭据或 Apple 签名材料上传到公开仓库或不可信在线签名服务。
- 也可用 Mac 上的 Xcode 打开 `ios/OVHPanel.xcodeproj`，为 OVHPanel target 选择自己的 Signing Team（若 Bundle ID 冲突则改为自己的），连接 iPhone 后用 Run 签名并安装。此方式是重新编译源码，不是直接安装未签名 IPA。

## 重建

往 `ios-ipa` 分支推送会单独运行 iOS 工作流，或从历史 Actions 记录中重新运行同一提交。工作流不在 `main`，不走依赖默认分支的 `workflow_dispatch`。本地装好完整 Xcode 和 iOS SDK 后可运行 `bash ios/build-ipa.sh`，产物在 `ios/dist/`。流程不接入生产面板或 OVH API，不发布镜像或 Release，也不需要额外 GitHub Secrets。

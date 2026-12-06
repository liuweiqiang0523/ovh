# 幻影狙击手 · iPhone 客户端

1.4 使用五个独立的 SwiftUI 导航栈：首页、库存、队列、监控和设置。支持 iOS 16 或更新版本。没有内嵌网页；仅设置中可手动在系统浏览器打开控制台。关闭 App 不会停止服务端任务或监控。

## 首次使用

1. 在「设置」填写自己的面板 HTTPS 地址（可含端口和路径，不附带账号、查询参数或片段）。升级保留原有地址和应用标识。地址只存在设备设置中；API 使用地址的同源根路径 `/api/…`。必须使用设备信任的证书；API 不跟随重定向。
2. 若面板启用了登录，在首页输入面板账号。原生会话令牌、密码输入及读到的数据不落盘。退出原生会话、变更地址或结束进程会清除令牌与快照；浏览器会话独立。未初始化面板请先通过系统浏览器完成设置。
3. 首页只显示摘要和快捷入口。库存按机型、配置或机房搜索，详情列出硬件和各机房库存；监控展示引擎状态、区域查询问题及订阅详情。进入面板时读取快照，之后可下拉或用工具栏刷新；不轮询。刷新失败保留上次结果与时间，过期库存另有标记。
4. 队列支持筛选和任务详情。单任务暂停、恢复、修改重试间隔（1–86400 秒）和删除均需确认。恢复已有任务可能使服务端自动下单或付款，取决于该任务原有设置；删除不会撤销已提交订单。提交后重读队列，不自动重试写入；若未能确认成功，先核对队列。未提供新建、直接下单、支付设置、批量编辑或清空；监控在客户端中只读。

## API 对照

| 功能 | 面板接口 |
| --- | --- |
| 认证 | `GET /api/auth/status`、`POST /api/auth/login`；使用 `X-Auth-Token` |
| 库存（默认账户） | `GET /api/servers?showApiServers=true` |
| 队列 | `GET /api/queue` |
| 暂停 / 恢复 | `PUT /api/queue/:id/status`（`paused` / `running`） |
| 重试间隔 | `PUT /api/queue/:id/interval`（`retryInterval`） |
| 删除单项 | `DELETE /api/queue/:id` |
| 监控 | `GET /api/monitor/status`、`GET /api/monitor/subscriptions` |

## 本地测试

在 macOS 上运行 `bash ios/test.sh`。合成夹具不进 App target，测试通过注入传输执行，不连接服务器，也不运行下单测试。覆盖 HTTPS 地址校验、登录与会话、快照解析与恢复、库存搜索与可订判定、队列确认与取消、请求方法与字段、写入后重读、异常响应和会话切换。此脚本不覆盖界面交互、设备证书、签名或安装；完整 iOS 构建需 Xcode 和 iOS SDK。

## 下载与安装

- 在 GitHub Actions 找到 `ios-ipa` 分支的 **iOS unsigned IPA** 成功记录，登录 GitHub 下载 **OVHPanel-unsigned-arm64** Artifact，解压后取 `OVHPanel-unsigned-arm64.ipa`。Artifact 保留 30 天；可用 `shasum -a 256 -c OVHPanel-unsigned-arm64.ipa.sha256` 校验。
- **构建不需要 Apple 证书或描述文件，不等于普通 iPhone 能直接安装。** IPA 面向 arm64 真机且未签名。需要先在可信的本地签名工具中用自己的 Apple 开发签名及匹配的描述文件签名后安装；开发签名通常需要在 iPhone 上启用「开发者模式」。也可以使用 AltStore Classic 等在自己的电脑上以 Apple 账号重签并侧载（免费账号通常需每 7 天续签）。不要把面板凭据或 Apple 签名材料上传到公开仓库或不可信在线签名服务。
- 也可用 Mac 上的 Xcode 打开 `ios/OVHPanel.xcodeproj`，为 OVHPanel target 选择自己的 Signing Team（若 Bundle ID 冲突则改为自己的），连接 iPhone 后用 Run 签名并安装。此方式是重新编译源码，不是直接安装未签名 IPA。

## 重建

往 `ios-ipa` 分支推送会单独运行 iOS 工作流，或从历史 Actions 记录中重新运行同一提交。工作流不在 `main`，不走依赖默认分支的 `workflow_dispatch`。本地装好完整 Xcode 和 iOS SDK 后可运行 `bash ios/build-ipa.sh`，产物在 `ios/dist/`。流程不接入生产面板或 OVH API，不发布镜像或 Release，也不需要额外 GitHub Secrets。

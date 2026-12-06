# 幻影狙击手 · iPhone 客户端

1.3 默认打开 SwiftUI 原生只读概览，支持 iOS 16 或更新版本。「网页」标签仍可打开既有 WKWebView 控制台，不再随 App 启动加载。抢购任务和库存监控继续在服务端运行，关闭 App 不影响它们。

## 首次使用

1. 点「设置 HTTPS 地址」，填写自己的面板地址（可含端口和路径，不附带账号、查询参数或片段）。升级保留原地址；地址只保存在设备设置中，不随 IPA 分发。原生请求和网页前端相同，访问该地址同源根路径下的 `/api/…`，不使用地址里的路径作为 API 前缀。
2. 若面板启用了登录，请输入现有面板账号。原生使用 `/api/auth/status`、`/api/auth/login` 和 `X-Auth-Token`，不读取网页的登录会话。密码不落盘；会话令牌及数据快照仅存于内存。退出原生会话、变更地址或结束进程会清除它们；这不会退出已有的网页会话。未初始化的面板请先在网页控制台完成设置。
3. 概览显示监控引擎状态、订阅及最近库存状态、任务队列，以及默认 OVH 账户视图下的目录库存。可下拉或点右上角刷新。若某区块刷新失败，会保留其上次成功读取的内容和时间；服务端返回过期库存时另行标注。刷新不清服务端缓存、不下单、不改任务，也不轮询。目录读取仍可能触发服务端正常的缓存更新。
4. 面板必须使用设备信任的 HTTPS 证书。原生 API 不跟随重定向。「网页」标签仍保留网页会话和偏好；主页面限同源，手动点击的外部 HTTPS 链接交给系统浏览器。网页控制台原有功能不受原生只读限制。

## 本地测试

在 macOS 上运行 `bash ios/test.sh`，用离线夹具验证地址、登录协议、库存/监控/任务解析及失败恢复，不访问实际面板。完整 iOS 构建仍需 Xcode 和 iOS SDK。

## 下载与安装

- 在 GitHub Actions 找到 `ios-ipa` 分支的 **iOS unsigned IPA** 成功记录，登录 GitHub 下载 **OVHPanel-unsigned-arm64** Artifact，解压后取 `OVHPanel-unsigned-arm64.ipa`。Artifact 保留 30 天；可用 `shasum -a 256 -c OVHPanel-unsigned-arm64.ipa.sha256` 校验。
- **构建不需要 Apple 证书或描述文件，不等于普通 iPhone 能直接安装。** IPA 面向 arm64 真机且未签名。需要先在可信的本地签名工具中用自己的 Apple 开发签名及匹配的描述文件签名后安装；开发签名通常需要在 iPhone 上启用「开发者模式」。也可以使用 AltStore Classic 等在自己的电脑上以 Apple 账号重签并侧载（免费账号通常需每 7 天续签）。不要把面板凭据或 Apple 签名材料上传到公开仓库或不可信在线签名服务。
- 也可用 Mac 上的 Xcode 打开 `ios/OVHPanel.xcodeproj`，为 OVHPanel target 选择自己的 Signing Team（若 Bundle ID 冲突则改为自己的），连接 iPhone 后用 Run 签名并安装。此方式是重新编译源码，不是直接安装未签名 IPA。

## 重建

往 `ios-ipa` 分支推送会单独运行 iOS 工作流，或从历史 Actions 记录中重新运行同一提交。工作流不在 `main`，不走依赖默认分支的 `workflow_dispatch`。本地装好完整 Xcode 和 iOS SDK 后可运行 `bash ios/build-ipa.sh`，产物在 `ios/dist/`。流程不接入生产面板或 OVH API，不发布镜像或 Release，也不需要额外 GitHub Secrets。

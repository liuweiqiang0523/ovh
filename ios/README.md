# 幻影狙击手 · iPhone 客户端

SwiftUI + WKWebView；支持 iOS 16 或更新版本。App 直接加载既有面板的移动网页版，不内置服务端、不注入前端脚本。抢购任务和库存监控继续在原服务端运行，关闭 App 不影响它们。

## 首次使用

底部「首页 / 控制台 / 设置」为原生界面；控制台仍复用现有网页版。 已配置地址时默认直达控制台，可在设置中关闭；控制台支持下拉刷新和原生加载、重试界面。

1. 打开 App，点「填写 HTTPS 地址」。填自己的完整面板地址（可含端口和路径，不附带用户名、密码、查询参数或 `#` 片段），点「保存」。地址保存在 App 的本地设置中，不随 IPA 分发。
2. 在原网页的登录页登录；会话和网页偏好由 WKWebView 按站点保存在设备上，App 不另收集账号或密钥。底部「设置」可更换地址；控制台右上角可刷新。
3. 面板需使用设备信任的 HTTPS 证书。主页面限制在配置地址的同源（协议、主机、端口）；手动点击的外部 HTTPS 链接交给系统浏览器，不支持自动跳转到其他站点或依赖外部弹窗的登录流程。

## 下载与安装

- 在 GitHub Actions 找到 `ios-ipa` 分支的 **iOS unsigned IPA** 成功记录，登录 GitHub 下载 **OVHPanel-unsigned-arm64** Artifact，解压后取 `OVHPanel-unsigned-arm64.ipa`。Artifact 保留 30 天；可用 `shasum -a 256 -c OVHPanel-unsigned-arm64.ipa.sha256` 校验。
- **构建不需要 Apple 证书或描述文件，不等于普通 iPhone 能直接安装。** IPA 面向 arm64 真机且未签名。需要先在可信的本地签名工具中用自己的 Apple 开发签名及匹配的描述文件签名后安装；开发签名通常需要在 iPhone 上启用「开发者模式」。也可以使用 AltStore Classic 等在自己的电脑上以 Apple 账号重签并侧载（免费账号通常需每 7 天续签）。不要把面板凭据或 Apple 签名材料上传到公开仓库或不可信在线签名服务。
- 也可用 Mac 上的 Xcode 打开 `ios/OVHPanel.xcodeproj`，为 OVHPanel target 选择自己的 Signing Team（若 Bundle ID 冲突则改为自己的），连接 iPhone 后用 Run 签名并安装。此方式是重新编译源码，不是直接安装未签名 IPA。

## 重建

往 `ios-ipa` 分支推送会单独运行 iOS 工作流，或从历史 Actions 记录中重新运行同一提交。工作流不在 `main`，不走依赖默认分支的 `workflow_dispatch`。本地装好完整 Xcode 和 iOS SDK 后可运行 `bash ios/build-ipa.sh`，产物在 `ios/dist/`。流程不接入生产面板或 OVH API，不发布镜像或 Release，也不需要额外 GitHub Secrets。

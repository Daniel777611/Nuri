# Nuri Alpha for iPhone

Alpha 0.4.0 (1139) 将 Alpha0 的 SwiftUI 客户端接入原有 Nuri Alpha。后续 Alpha 功能在本分支的 `native-ios/Alpha` 维护，通过 `Alpha.xcodeproj` 的 `Alpha` scheme 构建。使用已锁定的 Swift Package 依赖。构建、归档与发布不再使用 Expo、React Native、Metro 或 JS 热更新。

## 渠道

- Apple 应用为 Nuri Alpha，App ID 为 `6831012896`，历史 Bundle ID 为 `com.ordashtech.nuri.beta`。保留原 Alpha 的 Google 回调、生产 APNs topic 和内外测组。
- 请求沿用 Testing-Backend-Alpha 的 HTTPS API。社区启用。应用内更新读取 `nuri-ios-release-feed` 分支的 `releases/ios.json` 中的 `channels.alpha`。
- SwiftUI 源自独立 Alpha0 的 `a7665d4`。Alpha0、Beta、Pro 是独立的分发目标。禁止把此工程用于它们的更新。
- 从 Alpha 1138 升级时用原有 Alpha 登录槽，恢复前调用 /auth/me 验证。保留原推送安装标识，不导入其他 App 的登录凭据或自动授予 AI 使用许可。

## 验收

使用同一个测试账号覆盖安装上一个 Alpha。检查账号、消息历史、退出再登录、授权提示、推送跳转、语音、社区和首页聊天。验证签名、版本、推送环境、邀请组和更新清单。对已有用户的本地状态和新安装分别记录结果。

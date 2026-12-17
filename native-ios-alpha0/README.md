# Nuri alpha0

独立的 iPhone SwiftUI 工程和 TestFlight 应用。打开 Alpha0.xcodeproj，选择 Alpha0 scheme。

- Bundle ID 为 com.ordashtech.nuri.alpha0，最低版本 iOS 15.1。
- 体验基准是 Nuri Alpha TestFlight 0.4.0 (1131)，冻结源码清单 SHA‑256 为 7872d0fee877f4fcf326057c583699b291951372de6aba705bb716aabc661981。
- 客户端使用 1131 签名包中的同一 HTTPS /api 入口、现有账号与 Bearer API 合约。签名、App 记录、测试组和本机凭据按 alpha0 的独立 Bundle ID 管理。
- Git 支线起点为 Testing-Backend-Alpha 的 98e21174067fe9f78cee7f3ed7b3b78410c0a148。

## 构建状态

TestFlight 构建 0.1.0 (1) 用于验证安装、启动和 Alpha 测试后端健康检查。

当前 SwiftUI 开发构建 (2) 使用 Alpha 的欢迎页资源与启动流程，接入邮箱账号流程、会话恢复、家庭档案、文本聊天及赞踩、今日推荐、站内通知详情和只读漂流瓶。独立 OAuth 与系统推送接入、完整媒体输入输出、推送阅读与收藏、社区写入和相关交互仍需迁移与对照验收。

从真实 Alpha 入口验证健康检查和未登录保护边界。完整真机对照同时覆盖已有账号启动、Google 登录、聊天和推荐数据、系统推送与跳转及社区操作。

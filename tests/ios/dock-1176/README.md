# Nuri Alpha 0.4.0 (1176) · 统一底部导航

首页、推送和社区共用推送页原有的底部导航。当前页面的图标显示粉色，并带浅色选中背景。社区内切换漂流瓶和育儿好友时，社区图标保持选中。进入聊天时隐藏底栏，为输入框保留空间。离开聊天后返回原来的标签页。

## 模拟器验收

在 iOS 27.2 模拟器使用独立包和合成账号，测试替换了启动、身份、网络与外部图片加载。应用代码使用原有 SwiftUI 工作区、社区、聊天、推送列表、详情和返回动作。测试包不接收真实推送，不访问真实用户，不使用签名或付费服务。

| 触控测试 | 核对内容 | 结果 |
| --- | --- | --- |
| testDock | 首页 → 推送 → 社区漂流瓶 → 育儿好友 → 聊天 → 返回社区 → 首页。核对四个按钮坐标、点击范围、唯一选中和聊天输入框 | PASS |
| testArticle | 首页文章 → 对应阅读器 → 轻触显示返回键 → 推送、图文、原文章首卡 | PASS |
| testVideo | 滑动首页轮播 → 视频 → 轻触显示返回键 → 推送、视频、原视频首卡 | PASS |
| testNearby | 滑动首页轮播 → 附近亲子活动 → 推送、活动、首条活动 | PASS |

XCUITest 核对按钮边界、点击操作和选中状态。另在同一模拟器上，用 1175 推送页截图作基准，比较本版 12 张带底栏的截图。核对四个图标的颜色和着色像素边界，各页面按钮点击区均为 72 × 46 pt。首页图标选中后，着色区域下沿比未选中时多 1 像素，其余边界一致。此项使用本地留存截图，未把图像收录在测试包中。下表使用视图状态和请求记录检查更细的路径，未模拟所有手势。未覆盖真机、真实账号、线上写入、网络媒体、其他版本的 iOS 或系统通知栏点击。

| 模拟器场景 | 核对内容 | 结果 |
| --- | --- | --- |
| reader | 从首页打开与所点文章 ID 匹配的阅读器 | PASS |
| articleBack | 关闭今日图文后留在推送的图文分类，首张为原卡 | PASS |
| videoBack | 关闭今日视频后留在视频分类，首张为原视频 | PASS |
| yesterdayArticle | 今日内容更新后，仍可阅读原先点中的昨日文章并定位到它 | PASS |
| yesterdayVideo | 按昨日视频原编号打开，返回后保留原视频 | PASS |
| personal | 个性化内容保留原推荐和对话标识 | PASS |
| nearby | 附近亲子活动直达活动分类 | PASS |
| refresh | 返回后保留位置，主动刷新后显示新列表且不重开详情 | PASS |
| ordinaryTab | 直接点推送时仍打开全部分类，热门话题可见 | PASS |
| reenter | 切回首页后再次通过推送标签进入，不重播上次跳转 | PASS |
| failedDetail | 详情已撤回时不代开另一篇，不记为已读，返回可看最新列表 | PASS |
| doubleTap | 连续触发两张卡时只打开第一张一次 | PASS |

## 本地复测

使用 Xcode 和一台已启动的 iOS 模拟器，把 SIMULATOR_UDID 设置为测试设备标识。在仓库根目录运行下面的脚本。模拟器安装独立的测试包，输出保存在临时目录中。

```bash
set -eu
kit="$PWD/tests/ios/dock-1176"
work="$(mktemp -d)"
python3 -B "$kit/stage.py" "$PWD/native-ios" "$work/src"
bash "$kit/build.sh" "$work/src"
bash "$kit/run.sh" "$work/src" "$SIMULATOR_UDID" "$work/proof" $(cat "$kit/cases.txt")
bash "$kit/touch/run-gestures.sh" "$work/src" "$SIMULATOR_UDID"
```

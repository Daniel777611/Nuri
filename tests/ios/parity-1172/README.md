# Nuri Alpha 0.4.0 (1172) · 首页、阅读、资料表单

## 复测范围

使用 iOS 27.2 专用模拟器，单独安装无签名的测试副本。XCTest 在模拟器中操作页面。其余场景从同一份 SwiftUI 代码启动，用隔离的合成数据和离线响应验证。每个场景单独启动并截图，结果只发布脱敏测量值。

| 范围 | 检查内容 |
|---|---|
| 推送首页 | 横向切换三张不同卡片，全部、图文、播客、视频、活动切换与恢复，空列表不伪造内容。|
| 收藏与话题 | 唤起和收起收藏面板，打开并退出我的收藏，从话题进入相应正文。个人历史不作为热门排序。|
| 阅读 | 检查标题上方的日期与听全文同排，静止时隐藏返回按钮，轻触与长按唤起，滑动后自动收起，点击后只退出一次。|
| 日期 | 分别检查文章、投递及推荐时间。仅给出日期时不拼接虚构的零点，只有推荐时间时注明推荐。旧缓存和跨日资料分别检查。|
| 内容 | 简、繁、英及长标题。兼容长文章节，保留来源，避免章节重复。|
| 孩子资料 | 展开、收起及键盘弹起时检查保存键位于表单最后。滚动到底后检查可见范围和性别选项间距。|

## 结果

34 项独立场景和 5 项界面交互测试均已通过（PASS）。首页 11 个控件的位置与尺寸符合 402 × 874 点画板。

[查看逐项结果](results.tsv) · [查看控件位置和尺寸](layout.tsv)

独立场景按同一测试构建的逐项复测结果汇总。经过复测的项目为 childKeyboard。原模拟器未显示屏幕键盘，额外的键盘检查未通过。换用相同型号和系统的独立模拟器，延长安装及启动等待时间后，按原有判定条件复测通过。键盘实际高度 329 点，滚动到底后保存键下沿距键盘 40 点。

热门话题测试使用带有明确编辑推荐标记的合成响应。普通推荐和历史记录不参与热门话题展示。未提供有效标记时展示空状态。阅读量排序及线上精选数据仍待后端确认。

## 复现

在本仓库根目录运行。准备一个已启动、屏幕尺寸为 402 × 874 点、已启用软件键盘的专用 iOS 模拟器，将其设备 ID 赋给 UDID。测试只使用临时目录和专用模拟器包名。

```bash
set -eu
kit=tests/ios/parity-1172
work=$(mktemp -d)
python3 -B "$kit/stage.py" native-ios "$work/src"
bash "$kit/build.sh" "$work/src"
bash "$kit/run.sh" "$work/src" "$UDID" "$work/proof" childKeyboard U1Lab U2Feed U2Scroll U2Delivery childMore childBottom childCollapsed U2 U1 U2Held U1Held U1Release U2Release U2List U2Priority U2EN U2TW U3 U1EnvelopeDay U1EnvelopeList U1CardDay U1Generated U1GeneratedList U2Day U2DayList U2DayMismatch U2Midnight U2Legacy U2LongForm U2SectionsWin U3LongForm U4Generated U4GeneratedList
bash "$kit/touch/run-gestures.sh" "$work/src" "$UDID"
python3 -B "$kit/verify-geometry.py" "$work"/gestures.*
```

## 边界

测试替换了应用启动入口，媒体与网络使用离线模拟。测试不访问正式账号或用户数据库，不发推送，不验证外部在线排序、真实收藏写入、语音播放、在线图片、家庭资料联网保存和真机操作。模拟器的触摸由 XCTest 合成，不代表所有屏幕与字体设置的像素一致性。上传和分发状态单独核实。

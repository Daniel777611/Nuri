# Nuri Alpha 0.4.0 (1174) · 热门话题

原列表只接受当日接口中带有编辑标记的卡片。标记缺失会使「全部」下的热门话题整块留白。此版本优先展示服务端明确选择的条目，在「全部」和「图文」中从 Nuri 已公开的 8 篇文章补足 3 个位置。内容按主题选取，没有将私人的推荐记录当成阅读量。今日推荐、已隐藏与负反馈条目不在补位列表中重复出现。媒体分类不混入图文。

## 实测范围

在 iOS 27.2 模拟器上用独立包和合成账号运行。测试调用同一推送页面与阅读器的状态、路由和网络解析代码，用 URLProtocol 拦截请求并核对路径、授权头和语言。首页与详情间的切换由测试驱动，不是物理手势测试。对照截图使用离线配图。测试不依赖账号、密钥、在线模型或远端服务。

离线场景验证网络中断时仍可阅读内置正文。移除或拒绝访问时不展示备份正文。收藏场景以合成的跨设备反馈记录还原条目，不向生产环境写入数据。英文、繁中版本仅替换已核对过且原文未改变的版本。另用客户端解码类型读取了 8 篇公开文章的 24 份三语匿名响应，核对了文章标识、正文和 HTTPS 来源。该项是独立检查，不包含在下方的模拟器场景数中，也不随包附上接口快照。

没有测试个人设备、真实账号、线上收藏写入、在线图片加载或阅读量排序。

## 复测

在本次提交的仓库根目录运行，需要 Xcode 和一台已启动的 iOS 模拟器。将 SIMULATOR_UDID 设为该模拟器标识。脚本只为测试副本替换启动入口、网络和图片载入，不修改原工程。结果和截图写入本次的临时输出目录。

```bash
set -eu
kit="$PWD/tests/ios/topics-1174"
out="$(mktemp -d)"
python3 -B "$kit/stage.py" "$PWD/native-ios" "$out/src"
bash "$kit/build.sh" "$out/src"
bash "$kit/run.sh" "$out/src" "$SIMULATOR_UDID" "$out/proof" $(cat "$kit/cases.txt")
```

## 模拟器记录

| 场景 | 结果 |
| --- | --- |
| defaultFeed | PASS |
| detail | PASS |
| back | PASS |
| editor | PASS |
| articleFilter | PASS |
| otherFilters | PASS |
| detailTW | PASS |
| detailEN | PASS |
| refresh | PASS |
| duplicate | PASS |
| hiddenAndDisliked | PASS |
| offline | PASS |
| switchOwner | PASS |
| noConsent | PASS |
| detailOffline | PASS |
| library | PASS |
| restore | PASS |
| editionEN | PASS |
| editionTW | PASS |
| removed | PASS |
| denied | PASS |

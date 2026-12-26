# Nuri Alpha 0.4.0 (1180) — 推送阅读与生成等待

## 验收结果

- PASS　iOS 模拟器 19 个场景。测试副本使用与此次工程一致的 312 个源码、资源及配置输入，自动设置独立标识，使用合成数据拦截网络请求。
- PASS　其中 8 个场景覆盖正文生成中、首次超时后继续等待、个性化推荐准备中、手动刷新使旧请求失效、同日等待时保留上次文章、模拟前后台切换、拒绝展示预览或明确不可发布的旧式内容。
- PASS　其余 11 个场景覆盖 U1 和 U2、不同字段命名、旧版兼容、普通短读、经验长文和版本绑定。长文用例包含 14 块、4 章、1 张独立首图、独立小结和 3 个来源。这些是合成用例的数值，文章根据实际内容分章。
- PASS　8 项独立的本机回环检查，覆盖内容版本、分支、反馈、已准备的内容集和收藏版本变化。

本轮验证客户端收到合成响应后的行为。日常生成服务、真实内容质量、设备后台挂起和真实推送另行验收。

## 复测

在 macOS 安装 Xcode 和 iOS 模拟器。在仓库根目录使用 Bash，设置 SIM_UDID 指向已启动的测试模拟器。运行器使用独立的模拟器应用，不需要账号或服务端。

```bash
set -euo pipefail
kit=tests/ios/push-1180
scratch=$(mktemp -d)
python3 -B "$kit/stage.py" native-ios "$scratch/src"
bash "$kit/build.sh" "$scratch/src"
bash "$kit/run.sh" "$scratch/src" "${SIM_UDID:?}" "$scratch/proof" $(cat "$kit/cases.txt")
python3 -B "$kit/loopback.py" native-ios/Alpha
```

模拟器运行器保存每个用例的标记、截图、输入摘要和 results.tsv。回环检查使用本地临时端口。请保留合成输入和真实账号的隔离。

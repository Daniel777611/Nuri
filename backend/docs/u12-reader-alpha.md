# 国际 Alpha｜U1/U2 阅读契约与 Mac 联调

**阶段：本地候选，不是线上接口已升级。** 基线为 Testing-Backend-Alpha@627b32f。
没有新增公开路由。新字段是可选扩展；没有新版字段的历史卡仍使用原来的渲染器。

| 场景 | 请求 | Mac 取什么 |
| --- | --- | --- |
| 今日 U1 | GET /api/feed/daily-post，原 tz、locale | state 为 ready 后取 card；保持 pending/empty/error 分支。 |
| 已投递 U1 | GET /api/feed/daily-post/{row_id} | 只按本账号的真实投递 ID 打开；card 内是当前仍可展示的该版。 |
| U2 列表 | GET /api/feed/personalized?presentation=category_cards | 取 items 中的 id、recommendation_id、content_category、prepared_content_set_id、content_version；不要用标题找文。 |
| U2 详情 | GET /api/feed/{id}/detail，传上行返回的 recommendation_id、content_category，以及非空时的 prepared_content_set_id | 正文在响应根对象，不是 card 下。静态精选不造资源集 ID；动态资源集沿用原时效。列表和详情的 content_version 必须相同。既有快照的账号/时效/隐私约束保留。 |

**渲染与交互**

- 以 push_template 和 subtype 分型：U1 visual_steps / quick_tip；U2 synthesis / experience。不可按字数、数组顺序或文章标题猜版型。
- blocks 有序；每块用 block_id、kind、heading、text、section_id、citation_ids、source_ids、asset_ids。U2 章节按 section_id 聚合，summary 独立。按原文顺序渲染，也可据此折叠。
- 参照 block.asset_ids 顺序在 assets 中按 asset_id 查找；展示 alt、caption，按 crop 的 x/y/width/height 对原图像素裁切。点开的图、页码和图注属于同一块。必需配图不存在时不发布；文字短读不强配图。
- 全文来源计数用 source_index，段内计数用 block.source_ids（不是 citation_ids 的长度）。citations 的 source_id/source_version/anchor 保留定位。
- 用同一版 read_aloud_text 作为朗读输入。切换 content_version 时丢弃旧朗读文本、播放进度与图片状态。现有语音接口未改为服务端按版本合成；不把模拟器验收当作真机音频验收。
- 当前绑定的稿件撤回、授权不足或版本不可用时，关闭旧内容，不以客户端缓存、本地 JSON、其他版本或旧摘要作替代。未登录/跨账号、过期资源集、内容不可用和暂时加载失败分别按现有 HTTP 响应处理。收藏和继续聊复用原内容定位，不能仅传显示标题。

**不连数据库的视觉联调**（在拥有这次设计样稿的 Mac 上）

在含本候选的工作树、已安装项目 Python 后端依赖的环境运行：

```shell
python -m backend.scripts.preview_reader "/path/to/sample" --port 8765
```

sample 目录包含 U1.json、U2.json、references.json 与 assets/。让模拟器对接
http://127.0.0.1:8765/api/feed/daily-post/sample-u1 和
http://127.0.0.1:8765/api/feed/sample-u2/detail；以相同协议、主机和端口解析演示用相对 /assets/ 路径。
只绑定本机 loopback。该应用不属于部署路由，不发通知，也不把样稿或许可写入内容池。真实设备的 localhost 不是 Mac。

验收原样稿：U1 四步、四个不同图框，第二步 1 篇来源而全文 2 篇；U2 四章、独立小结，全篇 3 篇，小结 3 篇。两份样稿 preview=true、publishable=false。测试空、缺图、撤回、账号切换；收藏/聊天回到原版而非另一篇。

**真实数据上线前置（此交付未执行）**

1. 仅 Nuri-Testing，先核对既有 V1 私有内容池。独立评审 backend/scripts/alpha_reader_editions.sql；它不是自动数据库迁移。对正文和素材拿到全文展示权、最终编辑审批、适用时的专业审核，再由内容池负责人录入带证据的版本。只允许贴链接的来源不能授予全文展示权。
2. 只读角色通过 available_reader_editions 取仍有效的审核版本；不授予渠道、App、匿名用户任何发布权限。服务端不接收由设备声明的审核或展示许可。相同来源有多个候选且无法唯一定位时不选；撤回和过期不降级成旧稿。
3. 国际 Alpha 和原 Nuri-Testing 绑定检查、既有审核池开关、NURI_READER_EDITIONS_ENABLED=1 三者都满足才启用。开关默认关闭。撤回开关使已绑定的正文不可读，不应清空用户收藏。不能把待审两稿导入推荐流来演示。
4. 以独立合成账号检查可见的列表、点击、收藏重开、朗读、继续聊、撤回后的表现，然后再决定扩大范围。这次工作没有迁移在线数据库、改部署变量或发布 iOS。

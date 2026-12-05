export const MODULE_LABELS = {
  chat: "对话",
  community: "社区",
  push: "推送与内容",
  other: "其他功能",
} as const;

type Module = keyof typeof MODULE_LABELS;
export type FeatureGroup = "regular" | "alpha" | "all";
export type Metric = { key: string; module: Module; label: string; alpha: boolean; subgroup?: MetricSubgroup };

export const SUBGROUP_LABELS = {
  articles: "文章",
  videos: "视频",
  nearby: "附近活动",
  notices: "其他通知",
  bottles: "漂流瓶",
  liveVoice: "实时语音",
} as const;

type MetricSubgroup = keyof typeof SUBGROUP_LABELS;

const FEATURE_SUBGROUPS: Readonly<Partial<Record<string, MetricSubgroup>>> = {
  daily_article: "articles",
  push_article: "articles",
  daily_video: "videos",
  push_youtube_video: "videos",
  nearby_activity: "nearby",
  push_nearby_activity: "nearby",
  alpha_nearby_events: "nearby",
  alpha_local_recommendations: "nearby",
  push_community: "notices",
  push_care: "notices",
  push_other: "notices",
  notifications: "notices",
  community_drift_bottle: "bottles",
  alpha_drift_bottle: "bottles",
  alpha_live_voice: "liveVoice",
};

const ACTION_LABELS: Record<string, string> = {
  screen_view: "进入页面", open: "打开", system_push_open: "点击系统推送",
  summary_view: "查看摘要", source_click: "点击原文或来源", chat_start: "继续和 Nuri 聊",
  registration_click: "点击报名", use: "使用", send: "发送", reply: "回复",
  comment: "评论", translate: "翻译",
};

type Definition = [raw: string, action: string, module: Module, label: string, canonical?: string];

const definitions: Definition[] = [
  ["chat", "send", "chat", "发送消息（输入方式未记录）"],
  ["chat_typed_input", "use", "chat", "打字输入"],
  ["chat_voice_input", "use", "chat", "语音输入（转写成功）"],
  ["voice_transcription_legacy", "use", "chat", "历史语音转写（入口未记录）"],
  ["alpha_live_voice", "use", "chat", "实时语音 · 发起通话"],
  ["alpha_live_voice", "send", "chat", "实时语音 · 已保存发言"],
  ["chat_image_recognition", "use", "chat", "图片识别请求完成"],
  ["chat_photo_upload", "send", "chat", "上传照片"],
  ["alpha_chat_media", "use", "chat", "对话图文／视频推荐"],
  ["alpha_product_comparison", "use", "chat", "育儿用品比较"],
  ["chat", "screen_view", "chat", "进入对话页面"],
  ["community_drift_bottle", "send", "community", "发送漂流瓶"],
  ["community_drift_bottle", "reply", "community", "回复漂流瓶"],
  ["community_drift_bottle", "comment", "community", "漂流瓶评论"],
  ["community_drift_bottle", "open", "community", "查看漂流瓶回复"],
  ["alpha_drift_bottle", "open", "community", "查看漂流瓶回复", "community_drift_bottle"],
  ["community_parent_chat", "send", "community", "和家长聊天 · 发送消息"],
  ["community_voice_input", "use", "community", "社区语音转写"],
  ["alpha_community_translation", "translate", "community", "社区翻译"],
  ["community", "screen_view", "community", "进入社区页面"],
  ["daily_article", "open", "push", "文章 · 打开内容"],
  ["daily_article", "summary_view", "push", "文章 · 查看摘要"],
  ["daily_article", "source_click", "push", "文章 · 点击原文"],
  ["daily_article", "chat_start", "push", "文章 · 继续和 Nuri 聊"],
  ["daily_video", "open", "push", "视频 · 打开内容"],
  ["daily_video", "summary_view", "push", "视频 · 查看摘要"],
  ["daily_video", "source_click", "push", "视频 · 点击视频来源"],
  ["daily_video", "chat_start", "push", "视频 · 继续和 Nuri 聊"],
  ["alpha_nearby_events", "use", "push", "附近活动 · 执行搜索"],
  ["alpha_nearby_events", "open", "push", "附近活动 · 查看搜索结果详情"],
  ["alpha_local_recommendations", "open", "push", "附近活动 · 查看推荐详情"],
  ["alpha_local_recommendations", "source_click", "push", "附近活动 · 点击官方来源"],
  ["alpha_local_recommendations", "registration_click", "push", "附近活动 · 点击报名"],
  ["nearby_activity", "screen_view", "push", "附近活动 · 进入页面"],
  ...Object.entries({
    article: "文章", youtube_video: "视频", nearby_activity: "附近活动",
    community: "社区", care: "关怀提醒", other: "其他通知",
  }).flatMap(([category, label]): Definition[] => [
    ["push_" + category, "open", "push", label + " · 打开通知"],
    ["push_" + category, "system_push_open", "push", label + " · 点击系统推送"],
  ]),
  ["notifications", "screen_view", "push", "进入通知列表"],
  ["home", "screen_view", "other", "进入首页"],
  ["tasks", "screen_view", "other", "进入任务"],
  ["library", "screen_view", "other", "进入知识库"],
  ["family", "screen_view", "other", "进入家庭资料"],
  ["profile", "screen_view", "other", "进入个人资料"],
  ["other", "screen_view", "other", "进入其他页面"],
];

const metrics = new Map<string, Metric>(definitions.map(([feature, action, module, label, canonical]) => [
  feature + ":" + action,
  { key: (canonical ?? feature) + "-" + action, module, label, alpha: feature.startsWith("alpha_"), subgroup: FEATURE_SUBGROUPS[feature] },
]));

export const knownMetrics = [...metrics.values()];

export function metricFor(feature: string, action: string): Metric | undefined {
  // The categorized event is shown instead of the compatibility rollup.
  if (feature === "notifications" && action !== "screen_view") return undefined;
  if (feature === "alpha_drift_bottle" && (action === "send" || action === "reply")) return undefined;
  const found = metrics.get(feature + ":" + action);
  if (found) return found;
  const related = definitions.find(([raw]) => raw === feature);
  return {
    key: feature + "-" + action, module: related?.[2] ?? "other",
    label: (related?.[3].split(" · ")[0] ?? feature) + " · " + (ACTION_LABELS[action] ?? action),
    alpha: feature.startsWith("alpha_"),
    subgroup: FEATURE_SUBGROUPS[feature],
  };
}

export function includesMetric(metric: Metric, group: FeatureGroup) {
  return group === "all" || metric.alpha === (group === "alpha");
}

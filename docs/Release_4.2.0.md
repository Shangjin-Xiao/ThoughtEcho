# ThoughtEcho v4.2.0 · Thoughter 正式版与千次 PR 里程碑 / Release Notes

> [!NOTE]
> ### 🚀 ThoughtEcho v4.2.0 版本发布
> 恰逢心迹仓库突破 1,000 个 PR，感谢大家的陪伴。本次更新距离上一正式版 v4.1.5 累计 93 个提交，带来了 Thoughter 正式版、按任务分配 AI 模型、笔记统一多选、多图与视频预览升级，以及存储、同步与安全链路的全面加固。
>
> 📖 **用户指南**: https://note.shangjinyun.cn/user-guide.html  
> 💡 **Thoughter 专属介绍**: https://note.shangjinyun.cn/thoughter/  
> 🌐 **官方网站**: https://note.shangjinyun.cn/

> [English Version](#-english-version)

---

## 🙋 用户篇：Thoughter 正式版与日常体验升级

### 💡 Thoughter 正式版与 AI 模型分配
- **Thoughter 正式版**：
  - 新增联网总开关；关闭后停用联网检索与网页读取，仅结合本地笔记与模型已有知识作答。
  - 支持展示 Gemini 思考过程、网页大纲与分段读取、对话平滑滚底，并修复衬线风格下 Markdown 加粗和标题字重失效、日期分组及链接跳转问题。
- **AI 对话与长期记忆同步**：
  - Thoughter 对话记录和已开启的长期记忆现已纳入备份、恢复与多端同步范围。
- **按任务分配 AI 模型**：
  - 重新梳理 AI 设置层级，支持基础模式（主力模型负责对话与后台记忆梳理，轻量模型负责周期洞察）与按功能独立指定模型。
  - 修复删除服务商后未及时持久化，以及周期回顾追问丢失引文上下文的问题。

### 📝 笔记多选与媒体预览
- **笔记统一多选与批量操作**：
  - 长按任意笔记即可进入多选模式，一次完成批量改标签、复制、导出 PDF 或删除，回收站也复用同一套操作。
- **多图滑动与视频全屏预览**：
  - 多图笔记支持左右滑动浏览，恢复展开预览图直开放大，补齐视频全屏播放，并修复空媒体越界与播放器释放问题。
- **编辑与快捷记事细节**：
  - 全屏编辑器支持键盘快捷键；修复快捷记事弹窗旧内容覆盖、仅含天气草稿误写坐标等问题。

### 🔔 通知、字体与流畅度
- **Android 智能推送一键珍藏**：
  - 收到回顾通知时，可在通知栏直接点击珍藏，不必打开应用。
- **内置字体与轻量引导**：
  - 扩充内置衬线字库，覆盖繁体中文与日文常用汉字；新增 4 项轻量功能提示气泡（长按多选、地图足迹回忆、按任务分配模型、预览手势）。
- **更稳、更顺手的日常体验**：
  - 优化笔记列表、回收站、快捷记事弹窗、探索页、地图回忆与分享卡片导出的流畅度与内存占用；修复地图回忆单点与小视口缩放崩溃等问题。

### 🛡️ 存储、同步与隐私安全
- **WebDAV 同步校验与排障**：
  - 强化媒体同步校验，并在连接测试中提供更直观的排障提示。
- **局域网同步与生物识别保护**：
  - 为局域网同步接收、备份还原、设置导入与助手数据补齐生物识别验证，并绑定局域网同步审批会话，防止未经确认修改本地数据。
- **Android 16KB 内存页适配**：
  - 完成本地存储去原生化迁移，完整适配新一代 Android 16KB 内存页设备。

### 🌍 社区贡献
- 新增土耳其语 README，感谢 [@Burakceliks](https://github.com/Burakceliks)。

---

## 💻 开发者篇：去原生存储、数据库演进与渲染隔离

> 📑 **研发知识库与全量技术文档索引**：[`docs/INDEX.md`](INDEX.md)

### 🗄️ 存储去原生化与数据库 Schema 演进
- **移除原生 MMKV 依赖（`#933`）**：
  - 移除原生 `mmkv` 依赖以完整适配 Android 16KB 内存页，保留纯 Dart 冷升级迁移路径，并补充 KV 引擎就绪态迁移水位守卫与草稿 ID 冲突防护。
- **笔记扩展属性容器与部分索引（`#958`, `#964`, `#968`, `#969`, `#984`）**：
  - `quotes` 升级至 Schema v22 / v23，引入 `ext_attributes` 扩展属性容器支持跨版本无损同步；为 `quotes.sentiment` 新增非空条件部分索引，退役 `idx_quotes_is_deleted` 替换为回收站部分索引，并优化列表投影查询与 `Quote` 反序列化快路径。
- **会话与记忆库演进（`#970`, `#1000`）**：
  - `chat.db` 升级至 Schema v4，增补复合索引并改写空会话 `NOT EXISTS` 查询；`agent_memory.db` 改为按需延迟建连并合并为 v5 单次迁移。
- **查询契约与并发一致性（`#943`, `#944`, `#956`, `#1002`）**：
  - 收敛单航班查询超时契约与分页错误恢复、修复后台刷新快照回滚竞态；新增写入纪元过滤、批量标签初始化与只读 Schema 快路径，修复标签流并发乱序、快捷弹窗旧 `deltaContent` 覆盖与 AI 跳转落库竞态。

### 🔄 同步校验、安全鉴权与 AI 管线
- **WebDAV 三层校验与诊断（`#935`, `#994`）**：
  - 新增三层媒体引用校验、指纹缓存与下载哈希校验，并提供只读 `PROPFIND` 结构化连接错误诊断。
- **局域网同步与生物识别纵深鉴权（`#934`, `#950`, `#951`, `#965`）**：
  - 加固 LocalSend HTTP/发现校验与 LWW 未来时间戳防护，绑定审批会话并隔离多库合并入口；为局域网同步接收、备份还原、设置导入与助手数据补齐单次生物识别令牌门禁。
- **AI 模型路由与 Agent 工具链（`#936`, `#937`, `#942`, `#948`, `#973`, `#975`, `#995`）**：
  - 支持按任务分配模型与 `models.dev` 元数据兼容层，打通 AI 对话与长期记忆的备份/同步链路，新增 Gemini 思考过程展示与 `web_fetch` 大纲/分段读取；修复并行流式 `tool_calls` 参数拼接与服务商删改持久化问题。

### ⚡ 渲染隔离、后台分流与工程治理
- **列表、编辑器与多页面减负（`#927`, `#928`, `#931`, `#932`, `#954`, `#966`, `#967`, `#971`, `#981`, `#982`, `#985`, `#988`, `#989`, `#990`, `#991`, `#992`, `#993`, `#998`, `#999`）**：
  - 移除冗余 `BackdropGroup` 与动画控制器，收敛卡片单点 `LayoutBuilder` 与 `RepaintBoundary` 隔离，优化单遍解析双缓存、回收站单项订阅、地图回忆全量内存加载与稳定标记缓存、探索页单遍周期快照及快捷记事弹窗非阻塞开窗。
  - 编辑草稿改为基于文档变更流与修订指纹按需持久化；合并富文本单次解码校验并将后台 Isolate 分流阈值下调至 256K。
- **网络、媒体与导出优化（`#939`, `#940`, `#955`, `#959`）**：
  - 实现本地网络状态快速短路与并发 DNS 竞速、分享卡片 PNG 编码下沉后台 Isolate、流式媒体复制去除逐块刷盘并优先同盘重命名。
- **构建、发布与仓库规范（`#938`, `#941`, `#949`, `#978`）**：
  - 统一 Android/iOS 构建号生成逻辑，完善 Google Play 渠道更新路由与最小权限裁剪，强化仓库 lint 门禁并将 GitHub Actions 锁定至 commit SHA。

---

<a id="english-version"></a>

## 🌐 English Version

### 🚀 ThoughtEcho v4.2.0 Release Notes · Thoughter General Release & 1,000 PR Milestone

As ThoughtEcho passes 1,000 pull requests, thank you all for being with us. Spanning 93 commits since v4.1.5, v4.2.0 brings Thoughter out of beta, adds per-task AI model routing, unified note multi-select, upgraded media previews, and broad improvements across storage, sync, and security.

---

### 🙋 For Users: Thoughter General Release & Everyday Upgrades

#### 💡 Thoughter General Release & AI Model Routing
- **Thoughter out of beta**:
  - Added a master web-access toggle. When turned off, web search and page fetching are disabled so your model answers using local notes and its existing knowledge only.
  - Added Gemini thinking display, outline and paged web reading, smooth scroll-to-bottom, and fixes for serif Markdown heading/bold weights, date grouping, and link handling.
- **AI chat and long-term memory sync**:
  - Thoughter chat history and enabled long-term memory now back up, restore, and sync across devices alongside your notes.
- **Per-task AI model routing**:
  - Reorganized AI Settings with a basic split (primary model for chat and background memory reflection, lightweight model for periodic insights) and per-feature model assignment.
  - Fixed provider deletion persistence and missing quote context on follow-up questions.

#### 📝 Unified Multi-Select & Media Previews
- **Unified multi-select and batch actions**:
  - Long-press any note to select multiple items and batch edit tags, copy, export to PDF, or delete, shared with Trash.
- **Multi-image swipe and fullscreen video preview**:
  - Swipe left or right across multi-image notes, tap expanded preview images to zoom directly, switch videos to fullscreen while playing, and avoid empty-media or player disposal crashes.
- **Editor and quick-add refinements**:
  - Added keyboard shortcuts to the full-screen editor and fixed stale rich-text overwrites and weather-only draft coordinate bugs.

#### 🔔 Notifications, Fonts & Smoothness
- **Silent notification favorite on Android**:
  - Favorite a resurfaced note directly from the Smart Push notification without opening the app.
- **Expanded CJK serif font and feature tips**:
  - Expanded the bundled serif font subset for Traditional Chinese and Japanese kanji, and added 4 lightweight feature tips (multi-select, map memories, model routing, preview gestures).
- **Smoother daily performance**:
  - Improved scrolling, opening speed, and memory use across the note list, Trash, quick-add sheet, Explore, Map Memories, and share-card export, and fixed Map Memories NaN zoom crashes on single-point or small viewports.

#### 🛡️ Storage, Sync & Security
- **WebDAV verification and diagnostics**:
  - Strengthened media sync verification and added clearer connection troubleshooting hints.
- **LAN sync and biometric protection**:
  - Added biometric verification for LAN sync receive, backup restore, settings import, and assistant data import, and bound LAN sync approvals to sessions.
- **Android 16KB page-size support**:
  - Completed the move to pure-Dart local storage for full Android 16KB memory-page compatibility.

#### 🌍 Community
- Added Turkish README thanks to [@Burakceliks](https://github.com/Burakceliks).

---

### 💻 For Developers: Pure-Dart Storage, Schema Evolution & Rendering Isolation

> 📑 **Documentation Index & Technical Specifications**: [`docs/INDEX.md`](INDEX.md)

#### 🗄️ Pure-Dart Storage & Schema Evolution
- **Native MMKV Removal (`#933`)**:
  - Removed the native `mmkv` dependency for Android 16KB page-size compatibility while retaining the pure-Dart cold-upgrade migration path, with KV readiness watermarks and draft ID collision guards.
- **Extensible Note Attributes & Partial Indexes (`#958`, `#964`, `#968`, `#969`, `#984`)**:
  - Upgraded `quotes` to Schema v22 / v23 with an `ext_attributes` container for lossless cross-version sync, added a non-null partial index on `quotes.sentiment`, replaced `idx_quotes_is_deleted` with a Trash partial index, and optimized list query projection and `Quote` deserialization.
- **Chat & Memory DB Evolution (`#970`, `#1000`)**:
  - Upgraded `chat.db` to Schema v4 with composite indexes and `NOT EXISTS` empty-session queries; deferred `agent_memory.db` initialization on demand with a single v5 migration.
- **Query Contracts & Concurrency (`#943`, `#944`, `#956`, `#1002`)**:
  - Hardened single-flight query timeouts, pagination recovery, and background refresh rollback races; added mutation-epoch filtering, batched tag init, read-only schema fast path, and fixes for concurrent tag stream ordering, stale `deltaContent` overwrites, and AI navigation save races.

#### 🔄 Sync Verification, Biometric Gates & AI Pipeline
- **WebDAV Three-Tier Verification & Diagnostics (`#935`, `#994`)**:
  - Added three-tier media verification, fingerprint caching, download hash checks, and read-only `PROPFIND` structured connection diagnostics.
- **LAN Sync & Biometric Token Gates (`#934`, `#950`, `#951`, `#965`)**:
  - Hardened LocalSend HTTP/discovery validation and LWW future timestamp guards, bound sync approvals to sessions, isolated multi-database merges, and added single-use biometric token gates across LAN sync receive, backup restore, settings import, and assistant data import.
- **AI Routing & Agent Toolchain (`#936`, `#937`, `#942`, `#948`, `#973`, `#975`, `#995`)**:
  - Added per-task model routing, `models.dev` metadata compatibility, full AI chat and memory backup/sync, Gemini thinking display, and `web_fetch` outline/line-range reads; fixed parallel streaming `tool_calls` argument concatenation and provider deletion persistence.

#### ⚡ Rendering Isolation, Offloading & Engineering
- **UI & List Pipeline (`#927`, `#928`, `#931`, `#932`, `#954`, `#966`, `#967`, `#971`, `#981`, `#982`, `#985`, `#988`, `#989`, `#990`, `#991`, `#992`, `#993`, `#998`, `#999`)**:
  - Removed orphaned `BackdropGroup` wrappers and redundant animation controllers, consolidated card `LayoutBuilder` and `RepaintBoundary` isolation, and optimized single-pass parsing caches, Trash item subscriptions, Map Memories marker caching, Explore period snapshots, and non-blocking quick-add opening.
  - Switched draft persistence to on-demand revision-fingerprint saves and lowered the rich-text background Isolate threshold to 256K.
- **Networking, Media & Export (`#939`, `#940`, `#955`, `#959`)**:
  - Added local connectivity fast short-circuit and concurrent DNS racing, offloaded share-card PNG encoding to background Isolates, and removed per-chunk flush overhead during streaming media copy.
- **Build, Play Distribution & CI (`#938`, `#941`, `#949`, `#978`)**:
  - Unified Android/iOS build numbering from git commit count, refined Google Play update routing and minimal permissions, expanded repo lint rules, and pinned GitHub Actions to commit SHAs.

---

**Full Changelog**: https://github.com/Shangjin-Xiao/ThoughtEcho/compare/4.1.5...4.2.0

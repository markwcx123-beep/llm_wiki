# LLM Wiki Fork 改造 — v0.6.13 同步说明

> 基准提交：`e08cfce65aad8b76b13546a081c1a8d4422b70c3`（上游 v0.6.13，tag `v0.6.13`）
> 分支：`main`（改造版）；`master` 为上游纯净镜像。
> 本文档记录 fork 特有改动的当前形态，供下次拉取上游新版本时参考合并。

**31 个文件变更，+2031/−37 行**（相对上游 v0.6.13 纯净树）

---

## 〇、从 v0.6.6 版本同步到 v0.6.13 的关键决策

上一版改造基于 v0.6.6。上游在 v0.6.6 → v0.6.13 之间重写了 ingest 队列与并发控制，
因此部分 fork 改动已被上游以更好的方式实现，本次同步做了如下取舍：

| 原 fork 改动 | v0.6.13 处理 | 原因 |
|---|---|---|
| `autoIngest` 移除外层 `withProjectLock`，仅写阶段加锁 | **删除**，直接采用上游实现 | 上游已按 `ingest-source\0<project>\0<source>` 分键加锁（同一源串行、不同源并行），并用 `runCommit` 在提交阶段获得项目锁 + 队列提交轮次，语义等价且更严格 |
| `ingest-queue.ts` 自建 `activeCount` / `taskAbortControllers` / `taskWriteFiles` | **删除**，采用上游 `activeRuns` + `IngestCommitCoordinator` | 上游同构且增加了队列持久化、暂停/恢复、用量上限自动恢复 |
| `processNext` 中 `activeCount < getMaxConcurrent()` | **保留语义，改为 `activeRuns.size < getMaxConcurrent()`** | `getMaxConcurrent()` 现基于上游 `workerLimit`，叠加时段调度 |
| `[ingest:timing] commit ...` 调试计时日志 | **未保留** | 纯调试输出，非功能特性 |
| 投机扫描（speculative scan） | **保留**，按上游队列结构重新实现 | 上游无此功能 |
| `computeIngestGenerationMaxTokens` Custom 端点截断 | **保留**（该函数上游未改动） | 功能仍需要 |

---

## 一、Rust 后端 (`src-tauri/`)

### 1.1 应用入口 (`src/lib.rs`)

- `is_headless()`：读取 `LLM_WIKI_HEADLESS` 环境变量
- `show_window` / `hide_window` 两个 Tauri command（用于 headless 下编程控制窗口）
- `tauri-plugin-single-instance` 注册：**仅在非 headless 时注册**，避免 headless 启动闪窗；重复启动时唤起已有窗口
- `setup` 闭包：headless 时在插件初始化前先 `hide()`，初始化后再 `hide()`；正常模式末尾 `show()`
- macOS `Reopen` 事件增加 headless 守卫
- `invoke_handler` 追加 `show_window` / `hide_window`

### 1.2 CLI 参数 (`src/main.rs`)

- `-v` / `--version`：打印 `llm-wiki v<version>` 后退出
- `-h` / `--help`：打印用法与选项后退出

### 1.3 API Server (`src/api_server.rs`)

新增 5 个路由：

| 路由 | 鉴权 | 功能 |
|---|---|---|
| `POST /api/v1/window/show` | 免鉴权 | 显示并聚焦主窗口 |
| `POST /api/v1/window/hide` | 免鉴权 | 隐藏主窗口到托盘 |
| `POST /api/v1/projects/activate` | 需鉴权 | 按 `projectId` 激活项目，emit `api://project-activate` |
| `POST /api/v1/projects/:id/ingest/cancel-all` | 需鉴权 | emit `api://ingest-cancel-all` |
| `POST /api/v1/config/reload` | 需鉴权 | 清理配置缓存并 emit `api://config-reload` |

两个窗口路由插在 `is_token_required_request()` 判定**之前**，因此无需 token；
其余三个走上游标准鉴权链（含 `is_token_required_request` / `is_authorized`）。
新增 `ActivateProjectRequest`（`#[serde(rename_all = "camelCase")]`）与 `load_source_watch_config()`，
并引入 `tauri::Emitter`。

### 1.4 编译与配置

| 文件 | 改动 |
|---|---|
| `.cargo/config.toml` | 新增。Windows 使用 `rust-lld` 链接器 |
| `Cargo.toml` | 新增依赖 `tauri-plugin-single-instance = "2"`；`lto = "thin"` |
| `tauri.conf.json` | `productName` → `LLM_Wiki`；版本跟随上游 `0.6.13` |
| `tauri.windows.conf.json` | 主窗口 `visible: false`（headless 支持） |

---

## 二、前端核心 (`src/`)

### 2.1 Ingest 并发度（存储与设置）

- `stores/wiki-store.ts`
  - `LlmConfig` / `ProviderOverride` 增加 `ingestMaxTokens?: number`（默认 20480）
  - 新增 `IngestTimeSlot { id, label, startHour, endHour, concurrency }`
  - 新增状态与 setter：`ingestConcurrency`（默认 5）、`ingestConcurrencyScheduleEnabled`、
    `ingestConcurrencySchedule`、`speculativeScanEnabled`
  - `MineruConfig` 增加 `apiBase?: string`
- `lib/project-store.ts`
  - `reloadStore()`：强制重新读取 `app-state.json`
  - `saveIngestConcurrency()` / `loadIngestConcurrency()`
  - `saveSpeculativeScanEnabled()` / `loadSpeculativeScanEnabled()`
  - `normalizeMineruConfig()` 归一化 `apiBase`（空白回退 `https://mineru.net/api/v4`，首尾去空格）
- `components/settings/settings-types.ts`：`SettingsDraft` 增加上述 6 个字段
- `components/settings/settings-view.tsx`：`initialDraft()` 接收并回填上述字段，
  保存时持久化并发度与投机扫描；Store 绑定新增对应 selector/setter；
  上游新增的 `setIngestWorkerLimit(ingestConcurrency)` 仍然调用，保持两套并发入口一致
- `components/settings/sections/output-section.tsx`：新增「Ingest 并发数」输入框、
  「按时间段控制并发数」开关与时段面板（增删改、时间重叠检测并高亮、跨午夜支持）、
  「投机扫描」开关
- `components/settings/sections/llm-provider-section.tsx`：Custom 预设下显示 `ingestMaxTokens`
- `components/settings/sections/mineru-section.tsx`：Cloud 后端下显示 `apiBase`
- `components/settings/sections/about-section.tsx`：显示构建时间（`__APP_BUILD_TIME__`）

### 2.2 Ingest 队列 (`lib/ingest-queue.ts`)

在**上游 v0.6.13 实现之上**叠加两个 fork 特性：

1. `getMaxConcurrent()` — 时段感知的并发上限
   - `ingestConcurrencyScheduleEnabled` 且 schedule 非空时，按当前小时匹配时段（支持跨午夜），
     命中则用该时段 `concurrency`
   - 否则回退上游 `workerLimit`（由 `setIngestWorkerLimit` 设置）
   - `processNext()` 的启动循环与容量判断均改用 `getMaxConcurrent()`
2. 投机扫描（speculative scan）
   - `scheduleSpeculativeScan()`：worker 饱和且仍有待处理任务时，延迟 10s 触发
   - `runSpeculativeScan()`：逐个读取 pending 任务的源文件，命中 `checkIngestCache()`
     则直接从队列摘除并写一条 `Already ingested (unchanged)` 的活动记录，随后持久化队列
   - `pauseProcessing` / `pauseQueue` / `clearQueueState` / `restoreQueue` 均清理定时器

### 2.3 Ingest 生成上限 (`lib/ingest.ts`)

`computeIngestGenerationMaxTokens()`：仅当 `activePresetId === "custom"` 时，
用 `llmConfig.ingestMaxTokens`（默认 20480，下限 512）对动态分级结果做 `Math.min` 截断。

### 2.4 MinerU 自定义端点 (`lib/mineru.ts`)

- `API_BASE` → `DEFAULT_API_BASE` + `getApiBase(config)`
- `submitUrlTask` / `uploadFileForTask` / `pollTask` / `pollBatchTask` 增加 `apiBase` 参数
- `testMineruConnection()` 的 `Pick<MineruConfig, ...>` 增加 `apiBase`（保留上游 `localToken`）

### 2.5 App 入口 (`src/App.tsx`)

新增 3 个事件监听：

| 事件 | 行为 |
|---|---|
| `api://project-activate` | `openProject(path)` 后扫描 `raw/sources/`，把可摄入文件入队 |
| `api://config-reload` | `reloadStore()` + 重新加载 LLM/搜索/嵌入/多模态/代理/API/并发度配置 |
| `api://ingest-cancel-all` | 取消当前项目全部 ingest 任务 |

启动时额外加载 `ingestConcurrency` 与 `speculativeScanEnabled`；新增 `flattenFiles()` 辅助函数。

### 2.6 Sources 视图 (`components/sources/sources-view.tsx`)

`useEffect` 依赖增加 `fileTree`，文件树刷新后同步刷新 sources 列表。

---

## 三、国际化 (`src/i18n/`)

新增 key（`en` / `zh` / `it` / `ru` 四套齐全）：

- `settings.sections.about.buildTime`
- `settings.sections.llm.ingestMaxOutputTokens`
- `settings.sections.mineru.apiBase` / `apiBaseHint`
- `settings.sections.output.*`：`ingestConcurrency`、`ingestConcurrencyHint`、
  `ingestConcurrencyScheduleEnabled`、`scheduleHint`、`scheduleEmpty`、
  `slotLabel`、`slotLabelPlaceholder`、`slotStart`、`slotEnd`、`slotConcurrency`、
  `slotRemove`、`slotAdd`、`slotOverlapWarning`、`speculativeScan`、`speculativeScanHint`

`it` / `ru` 为本次同步新增的翻译，`npm run test:mocks` 的 i18n parity 测试已覆盖。

---

## 四、构建脚本（新增文件）

| 文件 | 说明 |
|---|---|
| `build.ps1` | Windows 构建：安装依赖 → tauri build → 去除版本号 → 自签名 |
| `run.ps1` | 进程管理、headless 操作说明、端口查询 |
| `scripts/inject-path-installer.mjs` | NSIS/WiX 安装包 PATH 注入 |
| `scripts/repackage-installer.mjs` | 安装包重新打包（makensis / candle+light） |
| `postcss.config.mjs` | 空配置，覆盖父目录 Tailwind v3 PostCSS 配置 |
| `src-tauri/.cargo/config.toml` | rust-lld 链接器配置 |

---

## 五、版本号

| 文件 | 版本 |
|---|---|
| `package.json` | `0.6.13` |
| `src-tauri/tauri.conf.json` | `0.6.13` |
| `src-tauri/Cargo.toml` | `0.6.13` |
| `src-tauri/Cargo.lock` | `0.6.13` |

版本号与上游保持一致，便于逐版本对比。

---

## 六、验证状态

- `npm run typecheck`：通过（0 错误）
- `npm run test:mocks`：139 个测试文件 / 2063 个用例全部通过
- Rust 编译：**未验证**（本机无 Rust 工具链）。改动均为**追加式**，未修改上游既有 Rust 逻辑；
  合并时已逐项核对 `run_guarded` / `resolve_project` / `rescan_project_files` /
  `load_app_state` / `invalidate_config_cache` 的签名。首次构建前请执行 `cargo check`。

---

## 七、下次合并上游的注意事项

1. **`api_server.rs`**：窗口路由必须保持在 `is_token_required_request()` 之前；
   上游若重构鉴权链（`is_token_required_request` / `is_agent_chat_request`），核对免鉴权范围。
2. **`ingest-queue.ts`**：`getMaxConcurrent()` 依赖上游 `workerLimit` 语义；
   若上游再改并发实现，需把时段逻辑迁移到新的并发控制点。
   投机扫描依赖 `checkIngestCache()` 与 `activeRuns` 的互斥关系（扫描时跳过在跑任务）。
3. **`ingest.ts`**：`computeIngestGenerationMaxTokens` 的 Custom 截断仅改函数体中部；
   上游若重构 token 计算需重新确认。
4. **`lib.rs`**：`tauri-plugin-single-instance` 注册与 headless 判断耦合，
   上游若调整 `setup` 顺序需保留「先 hide 再初始化」的前置守卫。
5. **新增文件**（不冲突但需确认携带）：`build.ps1`、`run.ps1`、`scripts/*.mjs`、
   `postcss.config.mjs`、`src-tauri/.cargo/config.toml`。
6. **版本号文件**：每次同步后同步更新 `package.json` / `tauri.conf.json` / `Cargo.toml` / `Cargo.lock`。

---

## 八、10.6.13：本地 API 契约扩展（性能/兼容）

fork 版本号采用「上游主版本 + 10」策略（上游 `0.6.13` → 本 fork `10.6.13`），
保证在任意版本比较中高于同代上游，避免降级误判。

本轮**只增不改**，所有新增均为可选参数或新端点，老客户端行为完全不变：

| 项 | 说明 | 兼容性 |
|---|---|---|
| `GET /api/v1/projects/:id/stats` | 一次返回 6 个计数（wiki_pages / source_files / source_documents / source_web / graph_nodes / graph_edges），30s TTL 缓存，`refresh=1` 强制刷新。计数含 index.md/overview.md，raw/sources 递归统计 | 新增端点；老客户端不调用即无影响 |
| `GET /files?partial=1` | 返回部分树 + `total` + `truncated` + `deadlineExceeded`，不再因超 maxFiles 直接 413 | 默认行为不变，仅显式传参时生效 |
| `GET /files?deadlineMs=N` | 遍历到截止时间即停止（配合 partial 返回部分结果） | 新参数，默认不启用 |
| `GET /graph?deadlineMs=N` | 图构建超时返回 504 而不是无限占用 | 新参数，默认不启用 |
| `GET /health` → `apiVersion` / `capabilities` | 客户端据此做能力探测与降级 | 纯新增字段，老客户端忽略 |
| `GRAPH_CACHE_TTL` 5s → 30s | 减少每轮轮询的 stat 开销；仍按文件指纹判定是否重建 | 引擎内部，对客户端透明 |
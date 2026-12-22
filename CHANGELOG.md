# Changelog

## [v3.5.14] — Dialog Close Button Unification, Caption Guard & /health Latency Readout

### 中文更新说明

- **弹窗右上角关闭按钮全面统一**：
  - 将更新弹窗（`update_dialog.dart`）、结构化编辑器（`prism_structured_editors.dart`）、外网暴露页（`exposure_page.dart`）、远端节点弹窗（`remote_nodes_dialog.dart`）及子 MCP 管理页（`sub_mcp_page.dart`）右上角不一致的关闭按钮统一为白底描边圆角胶囊 `PrismButton(label: '关闭', compact: true)`，与 `主入口 · 连接信息` 弹窗保持一致；保留底部操作栏原有逻辑。
  - 为 `PrismWindowCaptionButton` 增加 `minHeight: 32` 防御性高度约束（`prism_theme.dart`），避免悬停态被异常压扁裁切为窄红条并遮挡下方 `Tooltip`。
- **`/health` 连通性探测显示实时延迟（ms）**：
  - 在连接信息弹窗（`profile_dialogs.dart`）的 `HTTP 200` 状态胶囊中同步展示响应延迟（`✓ HTTP 200 · <N> ms`，等宽字体）；常规为绿色，超过 `800 ms` 自动切换为琥珀色提示。

### English Release Notes

- **Unified Dialog Close Buttons & Caption Button Guard**:
  - Standardized inconsistent top-right dialog close buttons across `update_dialog.dart`, `prism_structured_editors.dart`, `exposure_page.dart`, `remote_nodes_dialog.dart`, and `sub_mcp_page.dart` to the outlined pill `PrismButton(label: '关闭', compact: true)`, matching the connection info dialog while keeping bottom action bars unchanged.
  - Added a defensive `minHeight: 32` constraint to `PrismWindowCaptionButton` (`prism_theme.dart`) to prevent hover-state vertical collapse and clipping over its tooltip.
- **Inline `/health` Probe Latency Readout (ms)**:
  - Updated the `HTTP 200` status pill in `profile_dialogs.dart` to show probe RTT (`✓ HTTP 200 · <N> ms`, monospace), switching from green to amber above `800 ms`.

## [v3.5.13] — Cloudflared Auto-Restart, Persistent QUIC-to-HTTP/2 Fallback & SSE Keep-Alive Hardening

### 中文更新说明

- **Cloudflared 隧道稳定性与自愈增强**：
  - **异常退出指数退避自动重启**：为 `cloudflared` 子进程 `proc.exitCode` 增加自动重连机制（仅当 `!tp.stopped`），退避序列 `2s / 4s / 8s / 16s / 32s`（上限 `60s`），成功注册边缘节点后自动重置计数，主动停止时清理待执行定时器。
  - **修复 `edgeRegistered == true` 后忽略持续 QUIC 超时的问题**：新增 60 秒滑窗 `QuicTimeoutFallbackTracker`（阈值 3 次）。`auto` 模式下忽略偶发 1–2 次警告，但一旦持续超时即自动切换至 `http2` TCP 重连；保留 `auto` / `http2` / `quic` 三档协议可选。
- **Streamable HTTP SSE 保活加固**：
  - 在 `GET /mcp` 响应头补齐 `'connection': 'keep-alive'` 与 `'x-accel-buffering': 'no'`，与 `/sse` 保持一致，避免反向代理/中间层缓存或掐断心跳。

### English Release Notes

- **Cloudflared Tunnel Reliability & Auto-Healing**:
  - **Exponential Backoff Auto-Restart**: Automatically restarts unexpectedly exited `cloudflared` subprocesses (only when `!tp.stopped`) with `2s / 4s / 8s / 16s / 32s` backoff capped at `60s`, resetting attempts upon edge registration and cancelling timers on manual stop.
  - **Persistent Post-Registration QUIC Fallback**: Added a 60s sliding-window `QuicTimeoutFallbackTracker` (threshold 3) so `auto` mode ignores transient QUIC warnings after `edgeRegistered == true` while falling back to `http2` on persistent dial timeouts. Keeps `auto` / `http2` / `quic` selectable.
- **Streamable HTTP SSE Keep-Alive Hardening**:
  - Added `'connection': 'keep-alive'` and `'x-accel-buffering': 'no'` headers to `GET /mcp` responses to match `/sse` and prevent intermediary buffering/drops.

## [v3.5.12] — Worker-Isolate FS Architecture & Anti-Freeze Hardening

### 中文更新说明

- **文件系统遍历与高开销 IO 全面下沉至后台 Worker Isolate（彻底根治大目录卡死）**：
  - **`list_dir` / `glob_files` / `search_text`（纯 Dart 回退）/ `replace_text`**：桌面及原生平台通过不可变权限快照 `_FsAccessSnapshot` 将整棵递归遍历放入单次 `Isolate.run(...)` 后台执行，彻底解放主 Isolate 的 HTTP 服务（`/health`、`/mcp`、Dashboard）与 Flutter UI；新增统一遍历预算 `_FsWalkBudget`（15 秒超时、50,000 条目、5,000 目录安全上限），超限时优雅截断并给出原因；`glob_files`/`replace_text` 跳过无意义的 `lengthSync()`，`list_dir` 仅对最终输出的文件按需 stat；Android Shizuku/Root 桥接路径同步补齐预算与事件循环让出。
  - **底层 `PrivFs` 原语异步化 / Isolate 隔离**：`PrivFs.stat` 改为真异步 `FileSystemEntity.type` + `FileStat.stat`；`PrivFs.listDir`、大文件（≥128 KB）的 `PrivFs.readText` 编码解码以及原生 `PrivFs.delete` / `move` / `copy`（含递归目录复制）全部迁入 `Isolate.run(...)`。
  - **存储统计与清理异步化**：新增 `getStorageStatsAsync()` / `cleanStorageAsync()` 并在 `/storage`、`/storage/clean` 与控制台后端全面启用，避免大缓存目录扫描阻塞主线程。

### English Release Notes

- **Worker-Isolate Filesystem Traversal & Anti-Freeze Hardening**:
  - **Single-Isolate Recursive FS Tools**: Offloaded `list_dir`, `glob_files`, `search_text` (pure-Dart fallback), and `replace_text` recursive walks into a single `Isolate.run(...)` worker using an immutable `_FsAccessSnapshot` and `_FsWalkBudget` (15s timeout, 50k entries, 5k dirs safety caps), keeping the main HTTP server and Flutter UI responsive even during massive NTFS traversals.
  - **Async & Offloaded `PrivFs` Primitives**: Converted `PrivFs.stat` to true async I/O and offloaded `PrivFs.listDir`, large-file `PrivFs.readText` decoding (≥128 KB), and native `PrivFs.delete`/`move`/`copy` into `Isolate.run(...)`.
  - **Non-Blocking Storage Stats & Cleanup**: Added `getStorageStatsAsync()` / `cleanStorageAsync()` and wired `/storage`, `/storage/clean`, and `ConsoleBackendIo` to avoid synchronous recursive walks on the main isolate.

## [v3.5.11] — Web MCP Icon & CORP Compliance, Compact `tools/list`, Strict `S256` PKCE & About Page Layout Fix

### 中文更新说明

- **Web 端 MCP 图标与协议载荷大幅优化**：
  - **同源 HTTPS PNG 优先（`54 KB → <1 KB`）**：在公网 `https://` 域名下，`serverInfo.icons` 与 `/.well-known/mcp.json` 优先返回同源 HTTPS PNG/SVG 链接（`icon-128.png` → `icon-192.png` → `icon.png` → `icon.svg`），适配 Gemini / ChatGPT 等 Web 宿主端图片代理与 CSP 策略；本地 `localhost`/stdio 仍保留轻量 `data:` 兜底。
  - **`tools/list` 瘦身（省去 ~160 KB 重复 Base64）**：工具列表不再把 7KB Base64 图标重复粘贴到全部 22 个内置工具上，公网模式仅附 1 条同源 `icon-48.png` 短链，本地模式直接继承 `serverInfo.icons`。
  - **补齐浏览器跨源资源头与 OAuth 2.1 规范**：统一为 CORS 响应追加 `Cross-Origin-Resource-Policy: cross-origin`；OAuth 元数据 `code_challenge_methods_supported` 收敛为规范要求的 `['S256']`。
- **修复「关于与更新」页窄窗文字挤压成竖排的问题**：
  - 按右侧按钮数量动态抬高上下折叠阈值（4 按钮 `< 860px`、3 按钮 `< 720px` 自动换行），并在宽屏单行模式下限制按钮区最大宽度（`52%`），彻底杜绝任何窗宽下应用名称与副标题被挤成一列字。

### English Release Notes

- **Web MCP Icon, CORP & Handshake Payload Optimization**:
  - **Same-Origin HTTPS PNG First (`54 KB → <1 KB`)**: Over public `https://` origins, `serverInfo.icons` and `/.well-known/mcp.json` now prioritize compact same-origin HTTPS PNG/SVG URLs (`icon-128.png`, `icon-192.png`, `icon.png`, `icon.svg`) for Web client CSP/image-proxy compatibility, retaining compact `data:` URIs only for `localhost`/stdio.
  - **Slim `tools/list` (~160 KB Saved)**: Stopped repeating 7KB Base64 icons across all 22 tools; HTTPS hosts emit a single lightweight `/icon-48.png` URL and local hosts inherit `serverInfo.icons`.
  - **CORP Header & Strict OAuth 2.1 PKCE**: Added `Cross-Origin-Resource-Policy: cross-origin` to `_withCors` responses and narrowed `code_challenge_methods_supported` to `['S256']`.
- **Fix About & Update Header Text Squeezing**:
  - Dynamically raise the stacked-layout breakpoint based on visible action button count (`< 860px` for 4 buttons, `< 720px` for 3) and cap the single-row action bar to `52%` width so the title and subtitle never collapse into a narrow vertical column.

## [v3.5.10] — Desktop Anti-Freeze Hardening (Bounded Activity Payloads, Async File IO, Strict Win32 Job Guard & SSE Resilience)

### 中文更新说明

- **彻底根治大 Payload 与并发调用场景下的桌面端 UI 假死 / 卡死**：
  - **事件总线与活动日志参数裁剪**：新增 `truncateArgsForEvent()`，对进入 `StructuredEventBus` 的工具参数进行上限裁剪（单字符串默认 1200 字符预览 + 总行数/总字符数标注），彻底杜绝 45KB+ `create_file` 原文重复塞入内存历史与全量搜索索引；桌面端事件合批节流放宽至 `150ms`。
  - **活动详情面板懒加载与缓存**：右侧分屏详情面板改为仅在切换到 `Raw JSON` 标签页时才惰性格式化 JSON；代码预览区（`_StructuredCodeSheet`）语法高亮阈值调整为 8000 字符并缓存 `TextSpan`，同时对超长预览增加 240 行渲染上限，避免主线程布局/光栅化卡顿。
  - **主 Isolate 同步 IO 异步化与大 JSON 后台解析**：将 `PrivFs.readBytes`、`PrivFs.writeBytes` 改为全异步读写（去掉阻塞 NTFS/Defender 的同步 `writeAsBytesSync(..., flush: true)`），`McpLogger` 改用缓冲 `IOSink` 异步落盘；超过 16KB 的 JSON-RPC 请求体自动通过 `Isolate.run` 在后台解析。
  - **Windows 子进程树严格托管与管道合批**：`Win32ProcessJobGuard` 移除 `BREAKAWAY_OK`（改为纯 `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`），防止 `cmd.exe -> python.exe` 等孙进程逃逸成为孤儿进程；`ProcessManager` 对 `stdout/stderr` 管道增加 `50ms` 字节合批与单行 `4KB` 截断，避免高频日志流抢占主线程。
  - **HTTP / SSE 长连接兜底**：为 `HttpServer` 统一设置 `65s` `idleTimeout`，限制历史 SSE 最大并发会话数并淘汰最旧连接，为所有 SSE 心跳与事件推送增加异常保护。

### English Release Notes

- **Eliminate Desktop UI Freezes Under Large Payloads & Concurrent Tool Calls**:
  - **Bounded Activity Event Payloads**: Added `truncateArgsForEvent()` so `StructuredEventBus` stores compact previews instead of full 45KB+ `create_file` bodies; widened UI event batching to `150ms` and capped search-blob indexing size.
  - **Lazy Inspector JSON & Cached Syntax Highlighting**: Raw JSON pretty-printing now runs lazily only when the `Raw JSON` tab is active; `_StructuredCodeSheet` caches syntax-highlighted `TextSpan`s, lowers regex highlighting threshold to 8,000 chars, and caps preview lines to 240.
  - **Async File IO & Background JSON Decoding**: Replaced synchronous `readAsBytesSync`/`writeAsBytesSync(flush: true)` in `PrivFs` with async IO, switched `McpLogger` file output to buffered `IOSink`, and offloaded >16KB JSON-RPC `jsonDecode` to `Isolate.run`.
  - **Strict Win32 Job Guard & 50ms Pipe Coalescing**: Removed `BREAKAWAY_OK` from `Win32ProcessJobGuard` (`0x2000` pure `KILL_ON_JOB_CLOSE`) to stop orphan child trees, and added 50ms `BytesBuilder` coalescing + 4KB line cap on `ProcessManager` streams.
  - **HTTP/SSE Resilience**: Added `65s` `idleTimeout`, capped concurrent legacy SSE sessions (`32`), and guarded all SSE sink writes against closed-stream errors.

## [v3.5.9] — Android Root-Free Shizuku/Root Tunnel Execution (`playitd` & `cloudflared` `/data/local/tmp` Auto-Staging)

### 中文更新说明

- **彻底修复 Android 10+ 上启动 `playitd` / `cloudflared` 报 `Permission denied`（SELinux W^X 与 `noexec` 限制）**：
  - **免 Root 借道 Shizuku / Root 自动部署与执行（零 APK 体积膨胀）**：新增统一的 `ManagedBinaryProcess` 与 `/data/local/tmp/agent_mcp_bin/` 自动同步托管机制；启动 `playitd` 或 `cloudflared` 时自动原子复制并赋权 `chmod 755`（遇严格厂商 ROM 无法由 `shell` 直读 `Android/data/` 时自动回退本地回环写入），并以 `exec` 方式拉起，关闭时彻底清理无僵尸子进程。
  - **修复 `playitd` Unix Socket（`--socket-path`）与运行时目录**：持久化密钥文件仍保存在应用数据目录（重启不丢失）；在 Android 特权模式下运行时自动将 `playit.toml`（`600`）、`--cert-dir`、`--log-path` 与 `--socket-path` 落盘到 `/data/local/tmp/agent_mcp_run/playit_<id>/`，避开 FUSE 外部存储不支持 `AF_UNIX` 套接字的问题；未启用 Shizuku/Root 时给出清晰中文引导提示。
  - **全隧道链路与 32 位 ARM 架构同步打通**：同步覆盖 `PlayitManager`、`TunnelManager`（Quick / Token 模式）与 `manage_expose` 临时公网隧道，补齐 32 位 ARM（`playit-linux-armv7` / `cloudflared-linux-arm`）下载适配，并在 Shizuku / Root 激活后自动刷新版本号显示，同时预留 `nativeLibraryDir` 直跑探测。

### English Release Notes

- **Fix Android 10+ `Permission denied` When Launching `playitd` / `cloudflared` (SELinux W^X & External Storage `noexec`)**:
  - **Zero-Bloat Root-Free Shizuku / Root Binary Staging**: Introduces `ManagedBinaryProcess` and atomic `/data/local/tmp/agent_mcp_bin/` staging with `chmod 755` (automatically falling back to loopback byte push on strict vendor ROMs where `shell` cannot read `Android/data/`), launching via `exec` for clean termination without orphaned daemons.
  - **Dedicated Ext4/F2FS Runtime & Unix Socket Directory**: Keeps persistent `playit.toml` secrets inside app data while staging runtime `--secret-path`, `--cert-dir`, `--log-path`, and `--socket-path` under `/data/local/tmp/agent_mcp_run/playit_<id>/` to avoid FUSE `AF_UNIX` restrictions, with clear actionable guidance when Shizuku/Root is not yet enabled.
  - **Unified Coverage Across All Tunnels & 32-Bit ARM**: Covers `PlayitManager`, `TunnelManager` (`quick`/`token`), and `manage_expose` quick tunnels, adds `playit-linux-armv7` and `cloudflared-linux-arm` downloads, probes versions once Shizuku/Root activates, and detects `nativeLibraryDir` bundles automatically.

## [v3.5.8] — Out-of-Band HTTP Binary Data Plane (`manage_expose` Upload & Transfer Guide) & Structured Multi-Platform Cloud Mirrors

### 中文更新说明

- **零 Token 双向 HTTP 二进制数据平面（`manage_expose` + `/share/<id>` 全面升级）**：
  - **双模式双向写入支持（`allow_upload: true`）**：同时支持 **`folder` 文件夹双向收件箱**（目录不存在时自动建目录、嵌套子路径自动创建与 `overwrite_upload` 同名覆盖控制）以及 **`file` 单文件接收槽 / 替换**（支持传入尚未存在的目标文件路径作为待上传槽位，网页端自动渲染单文件拖拽上传页，客户端/AI 也可直接流式写入）。
  - **多协议流式上传与 `>100MB` 超大文件分片续传**：原生支持 **`PUT /share/<id>[/<subpath>]` 原始二进制流**、**`POST /share/<id>` 64KB 常量内存流式 `multipart/form-data` 解析器**（`curl -F` 多文件与中文文件名零边界污染，无尾斜杠请求不做 `302` 重定向避免请求体丢失）与 **`?append=1&offset=<bytes>&more=1` 分片追加**（网页端对 `>48MB` 文件自动按 `32MB` 切片上传，无缝穿透 Cloudflare Tunnel 单请求 100MB 限制）。
  - **原子落盘、完整性校验与一键回滚**：内置 `.part` 临时文件原子替换、流式 `SHA-256` 计算、`X-Expected-Sha256` 异常 `422` 拦截、覆盖前自动写入 `UndoStore`（可直接用 `undo_edit` 秒级回滚二进制旧版本）、`max_uploads` 限次即关、提取码保护及顶层 `OPTIONS` 跨域预检。
- **三层防误用 MCP 自说明体系与全端 Prism 同步**：
  - **AI 开箱即会用**：在全局 MCP `initialize` `instructions`、`read_file` / `create_file` 描述、二进制读取报错自愈提示以及 `manage_expose` 返回的 `transfer_guide`（预填提取码的 `curl -fL -T` / `curl -fL -F` 命令模板）三层同步引导大模型使用带外 HTTP 通道收发二进制文件。
  - **同源 Prism 控制台与网盘分目录归档**：桌面端、移动端与 Web 管理台同步新增「可上传替换 / 双向收件箱」胶囊徽章、已接收计数/字节统计、「`curl` 上传命令」复制项及单次即关配额；同时将四家网盘永久分享目录（`Agent MCP`）按 `windows/`、`macos/`、`linux/`、`android/` 及 `x64/`、`arm64/` 架构清晰归类。

### English Release Notes

- **Zero-Token Bi-Directional HTTP Binary Data Plane (`manage_expose` + `/share/<id>`)**:
  - **Folder Inbox & Single-File Upload Slot (`allow_upload: true`)**: Supports bi-directional binary uploads on both **`folder`** shares (auto-creating missing directories and nested subpaths with optional `overwrite_upload`) and **`file`** shares (allowing non-existent target file paths as pending upload dropzones or replacing existing files).
  - **Multi-Protocol Streaming & `>100MB` Chunked Uploads**: Supports raw **`PUT` binary streams**, constant-memory streaming **`POST multipart/form-data`** (`curl -F` multi-file & UTF-8 filenames with zero `302` redirect body loss), and **`?append=1&offset=<bytes>&more=1` chunked append** (browser UI auto-slices files `>48MB` into `32MB` chunks to bypass Cloudflare Tunnel's 100MB per-request limit), backed by atomic `.part` writes, streaming `SHA-256` (`X-Expected-Sha256`), `UndoStore` rollback (`undo_edit`), and `max_uploads` burn-after-upload quotas.
- **3-Layer MCP Self-Documentation & Structured OS/Arch Cloud Mirrors**:
  - Embeds clear binary-transfer instructions across MCP `initialize` `instructions`, `read_file`/`create_file` hints, and ready-to-run `transfer_guide` `curl` one-liners, paired with authentic `Prism*` upload controls across Desktop/Mobile/Web and organized `windows/`, `macos/`, `linux/`, and `android/` (`x64`/`arm64`) folders across all four cloud-drive mirrors.

## [v3.5.7] — Multi-Channel Cloud-Drive Updater (`download_channels`), Index-Only GitHub Releases & Legacy Update Compatibility

### 中文更新说明

- **支持多渠道网盘下载选择列表（`download_channels`）与提取码自动复制**：
  - **`version.json` 多渠道分发协议**：新增 `download_channels` 多链接数组（支持配置名称、推荐徽标、提取码 `code`、说明与平台过滤）与 `github_release_url` 发布页说明地址。
  - **同源 Prism 多渠道下载选择弹窗**：点击更新弹窗的 **「前往下载」** 或 **「服务配置 → 关于与更新 → 下载渠道」** 即弹出双层同心光棱多渠道面板；点选任意网盘渠道会自动将提取码复制到系统剪贴板并弹出轻提示，同时调用默认浏览器直达对应网盘或镜像页面，支持按当前设备平台智能筛选与一键展开全平台渠道。
- **完整保留应用内「一键升级」管线并无缝兼容旧版客户端（`<= v3.5.6`）**：
  - **一键升级随时可回切启用**：完整保留应用内断点下载、SHA-256 完整性校验与 `--installer` 安装向导热接管逻辑；当 `version.json` 中未挂载直链二进制（纯网盘分发模式）时自动聚焦「前往下载」，一旦后续在 `release_channels.json` 开启直链或自定义 `custom_assets` 即自动恢复「一键升级」按钮共存。
  - **旧版本客户端无感降级跳转**：针对 `<= v3.5.6` 旧版客户端，通过 `release_url` 主渠道重定向与更新说明顶部提取码透传，无论点击「一键升级」还是「前往下载」均可平稳跳转至网盘下载页或 GitHub Release 多渠道说明页。
- **纯索引化 GitHub Releases 工作流与一键多渠道同步脚本**：
  - `.github/workflows/releases.yaml` 默认仅向公开 GitHub Releases 发布 `version.json` 更新索引与中英双语更新日志（不公开挂载二进制安装包），同时新增 `scripts/sync_release_channels.py` 支持一键拉取全平台 CI 编译产物至本地待上传目录及秒级回写网盘链接。

### English Release Notes

- **Multi-Channel Cloud-Drive Updater (`download_channels`) & Auto-Copied Access Codes**:
  - **Multi-Mirror Manifest Schema**: Extends `version.json` with `download_channels` (`id`, `name`, `badge`, `url`, optional `code`, `subtitle`, and `platforms` filter) alongside `github_release_url`.
  - **Concentric Liquid Prism Channel Picker Modal**: Clicking **Download (`前往下载`)** in the update dialog or **Download Channels (`下载渠道`)** in **Service Setup → About & Updates** opens a native Prism multi-channel selector that automatically copies extract/access codes to the clipboard, shows a confirmation toast, and launches the chosen mirror in the browser.
- **Preserved 1-Click In-App Upgrade Pipeline & Legacy (`<= v3.5.6`) Client Compatibility**:
  - **Toggleable 1-Click Upgrade Coexistence**: Retains the full in-app downloader, SHA-256 verifier, and `--installer` handoff pipeline intact—automatically surfacing **1-Click Upgrade (`一键升级`)** whenever `assets` is populated while highlighting **Download (`前往下载`)** in cloud-drive-only mode.
  - **Seamless Legacy Client Fallback**: Configures `release_url` and inline access-code notes so `<= v3.5.6` clients cleanly redirect to the primary cloud-drive mirror or the GitHub Release channel directory without crashes.
- **Index-Only GitHub Releases Workflow & Channel Sync Utility**:
  - Updates `.github/workflows/releases.yaml` (`release_channels.json`) to publish only `version.json` and bilingual changelogs on public GitHub Releases by default, paired with `scripts/sync_release_channels.py` for 1-command local CI bundle staging and instant live channel updates.

## [v3.5.6] — Cloudflared TUN Fake-IP & QUIC Block Auto-Fallback (`http2`), Self-Healing Tunnel Error State & Transport Selector

### 中文更新说明

- **Cloudflare 隧道（Quick / Token / 外网分享）原生免疫 TUN 代理 Fake-IP 与 UDP `7844` 拦截**：
  - **启动前智能探测 Fake-IP 自动切换 `HTTP/2`**：启动 `cloudflared` 前自动探测 `region1.v2.argotunnel.com` 解析结果，若落在 Clash Party / FlClash / Mihomo / Sing-box / V2rayN 的 `198.18.0.0/15`、`28.0.0.0/8` 或内网透明劫持地址段，无需用户修改任何代理规则，直接以 `--protocol http2 --edge-ip-version 4` 启动 TCP 加密传输通道，约 2 秒稳定连通。
  - **运行期 QUIC 握手超时自动热切自愈**：在未使用 Fake-IP 但运营商、校园网或公司防火墙封禁 UDP `:7844` 导致 `failed to dial to edge with quic` 时，网关自动记忆网络特征并无缝重拉为 `HTTP/2` 模式，解决新版 `cloudflared` 默认 `auto` 持续卡死在 QUIC 重试的问题。
  - **边缘注册成功后自动清空握手期残留告警 + 新增协议切换开关**：一旦捕获到 `Registered tunnel connection` 确认边缘节点就绪，自动清除此前握手重试阶段残留的临时 `ERR` 文本，并在状态胶囊展示 `Quick 在线 · HTTP/2`；同时在「编辑接入入口」新增 `智能自动（防 TUN 拦截） / 强制 HTTP/2 / 强制 QUIC` 三档传输协议开关。

### English Release Notes

- **Zero-Config TUN Fake-IP & UDP `:7844` Block Immunity for Cloudflare Tunnels (`Quick` / `Token` / `manage_expose`)**:
  - **Pre-Flight Fake-IP Detection (`--protocol http2 --edge-ip-version 4`)**: Automatically probes `region1.v2.argotunnel.com` before spawning `cloudflared`; when DNS resolves into local TUN Fake-IP pools (`198.18.0.0/15`, `28.0.0.0/8`) or transparent local ranges (Clash / Mihomo / FlClash / Sing-box / Surge), launches directly over TCP `http2` without requiring users to edit proxy `fake-ip-filter` rules.
  - **Runtime QUIC-to-HTTP/2 Auto-Healing Watchdog**: Detects `failed to dial a quic connection` / `failed to dial to edge with quic` timeouts on UDP-blocked ISP, campus, or corporate networks and automatically relaunches the tunnel over `--protocol http2 --edge-ip-version 4`.
  - **Self-Healing Error Banner & Explicit Protocol Selector**: Automatically clears transient pre-registration `ERR` lines as soon as `Registered tunnel connection` is confirmed, surfaces `HTTP/2` in the live profile status pill, and adds a 3-way `Auto (TUN-Safe) / Force HTTP/2 / Force QUIC` selector in **Profile Editor**.

## [v3.5.5] — Playit.gg Persistent Tunnel & Claim Integration, Zero-Ping Startup & Installer Cleanup

### 中文更新说明

- **接入与隧道新增 `Playit.gg` 持久化公网隧道模式（`tunnel_mode: "playit"`）**：
  - **首次启动自动生成认领链接与登录绑定**：针对尚未绑定的服务入口，支持**随机认领链接**（自动生成 `https://playit.gg/claim/<code>`）与**指定认领码 / 既有密钥**（支持自定义偶数位十六进制认领码、认领 URL 或后台 64 位 `Agent Secret Key`）双模式切换；提供**「打开浏览器登录认领」**与**「复制认领链接」**一键操作，网页端点击 Approve 后后台自动完成 `/claim/setup` → `/claim/exchange` 握手并生成独立持久化密钥文件 `data/playit/playit_<id>.toml`（`secret_key = "..."`），重启电脑或服务无需再次登录。
  - **持久随机地址与指定域名双策略支持**：
    - **随机持久地址（`playit_domain_mode: "random"`）**：认领完成后自动通过 `/v1/tunnels/create` 创建或复用指向本机监听端口的持久化隧道（如 `*.gl.at.ply.gg:<port>`），跨重启保持同一固定公网地址，并智能区分非 `443` 端口 `http://` 与 `443` 端口 `https://` 端点方案。
    - **指定绑定域名（`playit_domain_mode: "custom"`）**：自动拉取账号名下已绑定的 `.playit.plus` 子域或外部自定义域名列表供点选填入，配合 `playitd` v2.0+ 原生 `--cert-dir` 自动签发并续期 Let's Encrypt HTTPS 证书（`tls_termination: "letsencrypt"`）。
  - **全平台 `playitd` 守护组件托管与同源 Prism 界面**：内置 Windows（`playitd-windows-x86_64-signed.exe`）、macOS Universal 与 Linux（`x64`/`arm64`）官方组件一键断点续传下载、暂停、本地导入与卸载；全面打通「编辑服务入口」弹窗、「服务配置 → 服务入口 / 外网与隧道」、「首次启动初始化向导」与 `manage_expose` 公网分享网关发现。
- **彻底移除安装向导退出时的 `cmd.exe /c ping 127.0.0.1` 自清理延迟进程**：
  - 将 `--installer` 安装向导退出并拉起主程序时的临时解压目录回收机制重构为 `--cleanup-temp-dir <path>` 进程内参数交接，由新启动的 `agent_mcp_app` 在自身异步事件循环内静默完成延迟清理，全程**零 `cmd.exe`、零 `ping.exe` 子进程派生**，消除进程树监控与安全软件对 `ping 127.0.0.1` 批处理延迟惯用法的误报。

### English Release Notes

- **Native `Playit.gg` Persistent Tunnel Integration (`tunnel_mode: "playit"`)**:
  - **First-Run Claim Link Generation & Persistent `playit.toml` Secret**: Supports both **Random Claim** (auto-generating `https://playit.gg/claim/<code>` on first run) and **Custom Claim / Secret Key** (accepting custom even-length hex claim codes, claim URLs, or existing 64-char `Agent Secret Key` credentials). Provides 1-click **Open Browser to Claim** and **Copy Claim Link** actions, polling `/claim/setup` and `/claim/exchange` in the background to persist per-profile `data/playit/playit_<id>.toml` secrets across reboots without re-authenticating.
  - **Random Persistent Allocation & Custom Domain Modes**:
    - **Random Persistent Endpoint (`playit_domain_mode: "random"`)**: Automatically provisions or reuses a persistent tunnel (`*.gl.at.ply.gg:<port>`) mapped to `127.0.0.1:<port>`, preserving a stable public address across restarts while accurately resolving `http://` vs `https://` schemes for non-443 TCP ports.
    - **Specified Custom Hostname (`playit_domain_mode: "custom"`)**: Fetches account domains (`/domains/list` for `.playit.plus` and external domains) as 1-tap selector pills and configures `playitd` v2.0+ native Let's Encrypt TLS termination (`tls_termination: "letsencrypt"` with `--cert-dir`).
  - **Cross-Platform `playitd` Lifecycle & 100% Authentic Prism UI**: Adds resumable download, pause/cancel, local binary import, and uninstall support for official `playitd` binaries across Windows x64, macOS Universal, and Linux (`amd64`/`aarch64`), integrated seamlessly across **Profile Editor**, **Service Setup**, **First-Run Onboarding Wizard**, and `manage_expose` public gateway auto-discovery.
- **Zero-Ping Post-Install Temp Directory Cleanup**:
  - Replaces the legacy `cmd.exe /c ping 127.0.0.1 -n 4` post-install temp cleanup command in `--installer` mode with an in-process `--cleanup-temp-dir` handoff to the launched `agent_mcp_app` instance, achieving **zero `cmd.exe` and zero `ping.exe` child processes** on startup and eliminating AV/EDR behavioral false positives.

## [v3.5.4] — Windows Multi-GPU & Remote-Desktop Anti-Freeze Hardening, Default Quick Tunnel & First-Run Onboarding Wizard

### 中文更新说明

- **Windows 多显卡 / 远程桌面环境防卡死与 `0xc0000005` 闪退深度修复**：
  - **`FLUTTERVIEW` `WM_GETOBJECT` 无障碍桥接防护（根治 `flutter_windows.dll` `0xc0000005` 闪退）**：针对向日葵（`OrayIddDriver`）、UU远程（`GameViewer`）、ToDesk 及部分中文输入法向子窗口发送 `WM_GETOBJECT` 探测消息、误激活 Flutter 3.47 Windows `AccessibilityBridge` 导致动态列表刷新时偶发访问违例崩溃与逐帧主线程卡顿的问题，在原生 `flutter_window.cpp` 中为 `FLUTTERVIEW` 子窗口挂载子类化守卫，仅在真实屏幕阅读器开启（`SPI_GETSCREENREADER`）或显式设置 `AGENT_MCP_ENABLE_A11Y=1` 时放行 UIA 桥接。
  - **Windows 默认切换稳态 Skia 渲染后端与虚拟显示器热插拔恢复**：在 `main.cpp` 默认关闭 Windows 端实验性 Impeller OpenGLES/ANGLE 后端（`ImpellerSwitch::Disabled`，可通过 `AGENT_MCP_IMPELLER=1` 或 `--enable-impeller` 显式开启），彻底消除核显 + 独显 + 远控虚拟显示驱动（`IddCx`）热切换时的 DXGI 交换链死锁；同时监听 `WM_DISPLAYCHANGE` 与 `WM_WTSSESSION_CHANGE` 会话重连通知并自动执行视口对齐与强制重绘。
  - **UI 主线程零同步子进程与高频事件帧合并**：彻底移除每 3 秒状态轮询中 `AutoStartManager` 同步调用 `reg.exe`、`getCloudflaredVersion` 同步调用 `cloudflared --version` 以及安装向导首帧同步调用 PowerShell 的主线程阻塞，全部改为异步缓存刷新；`Tailscale` 状态探测支持 30 秒后台静默续期；桌面日志流引入 `48ms` 帧级合并批处理，`stderr` 与 `crash.log` 增加断路器与去重限流保护。
- **主入口默认启用 Quick 临时公网隧道（开箱即用公网 HTTPS）**：
  - 全新部署时桌面端「主入口」（`default`）默认设为 **`Quick 临时隧道`（`tunnel_mode: "quick"`）**，启动后自动拉起 `cloudflared` 生成 `https://*.trycloudflare.com/mcp` 公网加密端点，无需配置域名或端口转发即可直接接入云端 AI 客户端；已有配置文件与自定义入口保持 100% 无损兼容。
- **首次启动初始化向导弹窗（OAuth 口令 · 公网隧道 · Tailscale 一键安装）**：
  - 全新安装首次打开控制台时自动弹出同源 **Prism 初始化设置向导**（也可随时从「服务配置 → 初始化向导」手动重新打开）：支持一键随机生成并复制高强度 **OAuth 2.1 授权密码**、切换主入口连接方式（Quick 临时隧道 / Token 固定域名 / 仅局域网与组网）并实时复制已连通公网 MCP 地址、自动检测本机 **Tailscale** 状态并提供 **Windows `winget` 一键安装 / 官网直达下载**，以及配置开机自启与静默驻留托盘。
- **图标边缘缓存优化**：将公共 Favicon 与图标路由缓存策略优化为 `public, max-age=3600, stale-while-revalidate=86400`，避免 CDN 边缘节点长时间滞留旧版图标缓存。

### English Release Notes

- **Windows Multi-GPU & Remote-Desktop Anti-Freeze / Anti-Crash (`0xc0000005`) Hardening**:
  - **`FLUTTERVIEW` `WM_GETOBJECT` Accessibility Guard (`flutter_window.cpp`)**: Subclasses the native `FLUTTERVIEW` child HWND to intercept unsolicited `WM_GETOBJECT` probes from remote-desktop virtual display / input hooks (Oray Sunlogin, UU GameViewer, ToDesk) and IMEs unless a real screen reader (`SPI_GETSCREENREADER`) or `AGENT_MCP_ENABLE_A11Y=1` is active — eliminating Flutter 3.47 Windows `AccessibilityBridge` `0xc0000005` access violations and per-frame `AXTree` UI-thread stalls.
  - **Stable Skia Default Renderer & Display/Session Hot-Swap Recovery (`main.cpp`, `flutter_window.cpp`)**: Defaults Windows rendering to Skia (`ImpellerSwitch::Disabled`, overrideable via `AGENT_MCP_IMPELLER=1` or `--enable-impeller`) to prevent Impeller OpenGLES/ANGLE swapchain deadlocks across hybrid iGPU + dGPU + `IddCx` virtual display setups, and handles `WM_DISPLAYCHANGE` + `WM_WTSSESSION_CHANGE` with automatic child viewport realignment and `ForceRedraw()`.
  - **Zero UI-Isolate Synchronous Subprocess Stalls & 48ms Event Coalescing**: Eliminates synchronous `Process.runSync('reg', ...)` and `cloudflared --version` calls from the 3-second UI status poll in favor of non-blocking async caches, adds background stale-while-revalidate caching for `tailscale status --json`, coalesces high-frequency MCP call-stream updates into 48ms frame batches, and adds self-healing `stderr` circuit breakers plus rate-limited async `crash.log` writes.
- **Default Quick Public Tunnel on Primary Entry (`tunnel_mode: "quick"`)**:
  - Fresh desktop installations now configure the primary entry (`default`) to **Cloudflare Quick Tunnel (`*.trycloudflare.com`)** out of the box for instant zero-config HTTPS MCP connectivity while preserving all existing user profiles and custom domain configs untouched.
- **First-Run Prism Onboarding Wizard Modal**:
  - Automatically launches a native **Prism Initial Setup Wizard** on fresh setups (and remains re-openable anytime from **Settings → Onboarding Wizard**) covering **OAuth 2.1 password setup** (with 1-click strong password generator), **primary tunnel mode selection & live MCP URL copy**, **live Tailscale detection + 1-click `winget` install / official download**, and **login auto-start / silent tray residency**.
- **Public Icon Cache Policy Refinement**: Updates unauthenticated icon & favicon `Cache-Control` headers to `public, max-age=3600, stale-while-revalidate=86400` so CDN edges refresh updated brand icons promptly.

## [v3.5.3] — Gemini Web & Strict-CSP MCP Icon Compatibility, Hybrid BMP+PNG `.ico`, `*.googleusercontent.com` OAuth Whitelist & Native Tray Flyout Prism Badge

- **Gemini 网页端与严格 CSP 宿主图标全链路修复**：
  - **`serverInfo.icons` 自包含 `data:image/png;base64,...` 置顶**：将 `64×64`、`128×128` 与 `48×48` 内联 PNG Data URI 提升至 `icons[0..2]` 首梯队（外链 `https://.../icon-192.png` 仅在确认为 `https://` 公网域名时置于末尾兜底），彻底避免 `gemini.google.com` / `claude.ai` 浏览器严格 `img-src` CSP 拦截首项第三方域名图片导致图标破损；同时为 `appIconSvg` 补齐显式 `width="64" height="64"` 固有尺寸属性，并对 `tools/list` 采用轻量级双项（`48×48` PNG + SVG）图标包降低载荷体积。
  - **Google Favicon 爬虫友好路由与反代 `https://` 自动识别**：免鉴权开放 `/robots.txt`、`/favicon-16x16.png`、`/favicon-32x32.png`、`/favicon-48x48.png`、`/favicon-96x96.png`、`/icon-128.png` 及根路径 `<link rel="shortcut icon" href="/favicon.ico">`（对齐 Google Favicon `48px` 整数倍抓取要求）；公网域名经 Cloudflare Tunnel 反代未透传 `X-Forwarded-Proto` 时自动推断为 `https://`，并将 `serverInfo.websiteUrl` 动态指向当前 HTTPS 实例根源以避免误抓 GitHub 图标。
  - **补齐 Gemini 自定义应用 OAuth 回调白名单**：默认白名单（`kDefaultOAuthRedirectUris`）与快捷预设新增 `https://*.googleusercontent.com/**`，原生放行 `oauth-redirect.googleusercontent.com` 重绑回调。
- **标准混合编码 Windows `.ico`、原生托盘菜单双环棱镜徽标与桌面 GUI 日志加固**：
  - **`16..128` `BMP/DIB` + `256` `PNG` 标准混合 `.ico`**：重写 `scripts/sync_brand_icons.py` 的 `.ico` 二进制封装器，小尺寸帧采用标准 32 位 BGRA `BITMAPINFOHEADER` DIB + 1-bpp AND 掩码，`256×256` 采用 PNG 帧，全面兼容 Win32 `LoadImageW`、`.NET csc /win32icon:`、桌面快捷方式与网页 Favicon 解析器。
  - **Windows 托盘弹出面板（`win32_window.cpp`）换装双环棱镜徽标**：移除托盘右键菜单左上角残留的旧版四角星矢量绘制，统一为高 DPI 抗锯齿双环折射棱镜徽标；子 MCP 列表遇到纯 `.svg` 远程图标时自动回退同源位图 Favicon；修复 Windows GUI 进程无控制台句柄导致 `stderr` 写入触发 `errno = 6` 的异常日志。

## [v3.5.2] — Default OAuth Callback Whitelist Mode, Full MCP Protocol Compliance (`icons`, Naming, `2024`–`2026` Dual-Stack, Sub-MCP Multimodal/Pagination, OAuth CIMD/`iss`), Smart 6-Tier Install Detection & Call-Stream Timestamps

- **默认开启 OAuth 2.1 回调地址白名单模式（`oauth_allow_all_redirects = false`）与通配符安全收敛**：
  - 全局配置、服务入口（Profile）与新建入口弹窗默认启用**指定回调白名单模式**（`oauth_allow_all_redirects: false`），开箱预置本地环回（`http://127.0.0.1:*/**`、`http://localhost:*/**`）与主流官方客户端回调通配符（Gemini `https://*.google.com/**` / `https://vertexaisearch.cloud.google.com/**`、Claude `https://*.claude.ai/**` / `https://claude.ai/**`、ChatGPT `https://chatgpt.com/**` / `https://*.openai.com/**`、Cursor `cursor://**`、VS Code `vscode://**`），拦截陌生第三方钓鱼回调域名的同时保持主流客户端零配置连接。
  - 单星号 `*` 收敛为单段主机/端口/路径匹配（`[^/?#]*`），阻断跨路径伪造子域绕过；双星号 `**` 匹配任意多级子路径与查询参数。
- **全链路对齐 MCP 官方图标规范（SEP-973 `icons` + 同源免鉴权图标 + OAuth `logo_uri` + Server Card）**：
  - **`Implementation.icons` 与 `Tool.icons` 补齐必选 `image/png`**：`scripts/sync_brand_icons.py` 自动将 `64×64` 同心折射棱镜 PNG 字节同步内嵌至 `version.dart`（`appIconPngDataUri`），`initialize` 与 `server/discover` 同时输出同源 `192×192`/`64×64` `image/png`、内嵌 `64×64` `image/png` Data URI（含 `light`/`dark` 主题标记）与矢量 `image/svg+xml`（`sizes: ['any']`），解决严格客户端拒收 SVG 显示字母占位符的问题。
  - **免鉴权同源图标与预连接发现路由**：遵循 MCP 规范「不带凭证从同源拉取图标」准则，在鉴权拦截器前放行 `/favicon.ico`、`/favicon.png`、`/icon.png`、`/icon-64.png`、`/icon-192.png`、`/icon-512.png`、`/apple-touch-icon.png`、`/icon.svg`、根路径 `/`（含全套 `<link rel="icon">`）与 MCP Server Card（`/.well-known/mcp.json`、`/mcp/server-card`），并在 OAuth `.well-known` 元数据中补齐 `logo_uri`。
  - **子 MCP 客户端反向图标解析**：自动解析并清洗下游子 MCP 的 `serverInfo.icons`，在桌面与 Web 控制台子 MCP 列表卡片中直接渲染真实上游图标。
- **MCP 跨版本双栈兼容（`2024-11-05` ↔ `2025-11-25` ↔ `2026-07-28`）、命名安全与子 MCP 深度补齐**：
  - **严格工具命名与 `Implementation` 字段分离**：`serverInfo` 分离机器标识 `name`（纯 ASCII slug）与人类可读 `title`、`description`、`websiteUrl`；`direct` 直挂子 MCP 工具引入 `buildSafeMcpToolName`（严格收敛至 `[A-Za-z0-9_-]{1,64}`，超 64 字符自动缩写加短哈希防碰撞，调用时无损还原原始工具名）。
  - **上下版本双向兼容**：服务端显式协商 `2024-11-05` ~ `2026-07-28`（未知未来版本规范回退至 `2025-11-25`），原生新增 `2026-07-28` 无状态 `server/discover`、`resultType: "complete"`、缓存 `ttlMs`/`cacheScope`、`_meta['io.modelcontextprotocol/serverInfo']` 与 CORS `Mcp-Method`/`Mcp-Name`；补齐 `resources/read`、`prompts/get`（桥接已启用子 MCP 资源与提示词模板）及 `logging/setLevel`、`completion/complete`。
  - **子 MCP 分页、协议头与多模态图片直通**：子 MCP 客户端补齐 `MCP-Protocol-Version` 请求头与纯 `2026-07-28` 服务端自动切换 `server/discover` 容错，支持多页 `nextCursor` 循环拉取，并打通下游 `image` / `audio` / `resource_link` / `structuredContent` 原生多模态内容块无损透传。
  - **OAuth 2.1 新规范对齐**：登录回调附带 RFC 9207 `iss` 防混淆参数，`.well-known` 补齐路径级子端点匹配、`authorization_response_iss_parameter_supported` 与 SEP-991 `client_id_metadata_document_supported`（原生拉取校验 `https://` CIMD 客户端元数据）。
- **Windows 安装器 6 级当前安装位置精准识别 + 调用流时间显示修复**：
  - 统一打通 SFX 零界面引导壳（`package_sfx.ps1`）与原生 Flutter `--installer` 向导（`installer_wizard_io.dart`）的 6 级检测链：`1) 命令行 --dir` → `2) 正在运行的 agent_mcp_app / agent-mcp 进程路径（覆盖免安装绿色版）` → `3) 注册表 HKCU\Software\AgentMCP\InstallDir（自动跳过已删除残留目录）` → `4) 开机自启项 HKCU\...\Run\AgentMCP` → `5) 桌面/开始菜单快捷方式 Agent MCP Console.lnk` → `6) 默认用户态目录`，并以同源 `PrismPill` 展示识别来源。
  - 修复桌面宽屏分栏模式（`splitMode`）下「活动与调用流」列表行因 `!widget.splitMode` 导致调用时间隐藏的问题，并在右侧详情检查器顶栏新增完整时间戳与来源胶囊展示。

## [v3.5.1] — 100% Authentic Prism Design System Unification Across Setup Wizard & Structured Editors

- **Windows 原生安装向导（`--installer`）全量对齐主工作台同源 Prism 视觉语言**：
  - **外框 + `24px` 超椭圆主舞台岛 + 原生标题栏**：移除平底 `Scaffold` 与原生 `IconButton`，完整复刻主界面 `c.sidebar` 建筑感外框包裹 `24px` 超椭圆舞台岛（含 `PrismSpecularRimPainter` 顶缘镜面高光与 `whisperShadow`），顶部 `44px` 拖拽栏换装真实 `PrismSparkIcon` 品牌徽标、6 色实时胶囊预览、下拉色板菜单与 Windows 11 矢量 `PrismWindowCaptionButton`（`1px` 最小化横线与红底悬停关闭叉号）。
  - **100% 纯正 `PrismButton`、`PrismSwitch`、`PrismListGroup` 与 `14px` 内凹输入框**：彻底清除向导内全部 7 处原生 Material `FilledButton`/`OutlinedButton`/`TextButton` 与原生 `Switch`，全部替换为 `999px` `StadiumBorder` 高光回弹胶囊 `PrismButton`、`38×22` 弹簧开关 `PrismSwitch`、`22px` `PrismListGroup` + `38×38` `13px` 内凹图标槽 `PrismSettingsRow` 以及 `999px` 渐变胶囊进度槽；移除目录输入框手写的 `10px` 覆盖边框，完整恢复全局 `14px` `c.recessed` 内凹输入框（含悬停 `ringHover` 与聚焦 `1.4px` `focusRing`），并在全新安装时自动将向导所选主题色同步至主程序配置。
  - **全量接入 `PrismSans + NotoSansSC` 同源字体栈**：清除向导内全部 16 处裸 `TextStyle(...)`，统一走 `serifTitleStyle`、`sansStyle` 与 `monoStyle`，并补齐 `buildPrismTheme` 全量 15 档 `TextTheme` 回退链，确保中英文与等宽数字 100% 锐利一致。
- **结构化编辑组件与新增弹窗同心圆角收口**：将通配符白名单卡片升级为带 `PrismSpecularRimPainter` 镜面高光的 `20px` 超椭圆卡片，快捷预设标签由原生 `ActionChip` 替换为紧凑 `PrismButton`，并将客户端一键接入、配置快照与子 MCP 在线调试台弹窗统一对齐为 `28px` 同心圆角。

## [v3.5.0] — Native Flutter Setup Wizard, Universal Sub-MCP OAuth 2.1 Hub, Switch-Driven Wildcard Whitelists & Full-Platform Audit Upgrade

- **真 Dart / Flutter 同源 Windows 安装向导（`--installer` 模式 + 极简零界面 SFX 引导壳）**：
  - 彻底移除旧版 `.NET 4.0` WinForms/GDI+ 独立绘制窗口，改为无感解压临时载荷并拉起原生硬件加速 `agent_mcp_app.exe --installer` 向导窗口（`660×520` Windows 11 原生 `DWMWCP_ROUND` 圆角），完整复用主程序全套 **Prism 双维主题（浅色/暗色 × 6 款主题色实时点选预览 + 光标精确落点水波纹扩散）**、同心折射棱镜矢量徽标与 Windows 11 现代 `IFileOpenDialog` 目录选择器。
  - 原生 C++ 启动层针对 `--installer` 自动绕过后台单实例互斥锁与托盘常驻钩子，避免后台托盘运行中双击安装包被静默吞没；自动识别已有安装目录切换「全新安装 / 无损覆盖升级」，遇到运行中实例时弹出毛玻璃确认卡片平滑关闭旧进程，完整保留 `config/`、`data/` 与 `logs/`，并在安装完成后通过独立自清理进程静默回收临时目录。
- **全协议子 MCP 中枢（OAuth 2.1 动态授权 + 五态传输 + 直挂穿透 + 可视化调试台）**：
  - **完整客户端侧 OAuth 2.1 授权引擎（`oauth2_pkce`）**：支持 `401 WWW-Authenticate` 自动探测 RFC 9728 受保护资源元数据、RFC 8414 / OIDC 双重授权发现、三级客户端身份协商（预设 Client ID → CIMD 元数据文档 → RFC 7591 动态客户端注册）、`S256` PKCE 浏览器回环一键登录、`resource` 受众绑定、`iss` 签发者校验、`403 insufficient_scope` 增量授权提示与后台静默 `refresh_token` 续期，令牌隔离存储于 `data/sub_mcp_tokens.json`；同步支持 `oauth2_client_credentials`（M2M）、`Bearer`、`API Key`（Header / Query）、`Basic` 与 `${ENV:VAR}` 环境变量占位注入。
  - **全栈传输、全原语与双模式挂载**：支持 `auto`（Streamable HTTP 遇到 `404/405` 自动无感回退 Legacy SSE）、`stdio` 热驻留池、`http`（会话过期自动重握手）、`sse` 与 `ws`（WebSocket JSON-RPC），并支持单服务独立 HTTP 代理与自签名证书开关；除 `tools` 外全面打通 `resources` 与 `prompts` 原语，支持 **网关聚合（`gateway`）** 与 **直挂主工具列表（`direct`，`<subname>__<tool>`）** 双模式切换、单工具细粒度启停、多客户端格式智能粘贴导入（Claude Desktop / Cursor / VS Code / 单行 `npx` / `uvx` / URL）以及内置 **Sub-MCP Playground 可视化在线调试抽屉**。
- **「默认全放行开关 + 逐行通配符列表」白名单交互重构**：
  - **OAuth 回调地址白名单（`oauth_allow_all_redirects`）**：新增顶层总开关（默认开启，允许任意回调地址以兼容各类本地随机端口与 Web AI 客户端）；关闭后平滑展开逐行增删卡片，支持 `*` / `**` / `?` 通配符（如 `http://127.0.0.1:*/callback`、`https://*.claude.ai/**`）与常用预设一键填入，并在静态客户端、RFC 7591 `/register` 动态注册与 `/authorize` 全链路统一强制校验；重新打开总开关时自动保留已填规则不丢失。
  - **目录访问白名单（`allow_all_roots`）**：全局设置与各独立接入入口（Profile）同步升级为「允许访问本机所有目录」总开关（默认开启）+ 关闭后逐行选择/输入目录或通配符规则（如 `D:\Projects\*`），每行均配原生文件夹浏览按钮，切换开关无损保留已有路径列表。
- **全仓深度体验审计修复与生产力能力扩展（内置工具扩充至 22 项）**：
  - **告别手写多行纯文本**：子 MCP 编辑弹窗的启动参数 `args`、环境变量 `env` 与自定义请求头 `headers` 全面升级为结构化逐行增删列表（自动对敏感密钥掩码显示），工作目录 `cwd` 补齐原生文件夹选择按钮。
  - **零外网泄露矢量二维码 & 外网分享持久化 + 双向投递**：移除原先请求外部 `api.qrserver.com` 的隐私泄露隐患，自研纯 Dart 零依赖 ISO/IEC 18004 离线矢量二维码引擎（服务端 SVG + 客户端 `CustomPainter`）；活跃分享条目自动持久化至 `data/exposures_state.json`（重启自动恢复未过期分享），并为文件夹分享新增可选 **访客拖拽上传（`双向收件箱`）** 开关。
  - **跨端细节打磨与生产力新特性**：修复启动首帧主题闪烁并将 6 款主题色同步至服务端 OAuth/分享网页；补齐 macOS 点击 Dock 重开窗口、Linux GTK 初始暗色背景适配与 macOS/Linux 应用内一键拉起升级包；新增细粒度高危能力开关（终端命令 / 后台进程 / 外网分享 / 剪贴板与截屏）、内置 `manage_clipboard` 与多模态 `capture_screen` 屏幕截图工具（共 **22 项**标准工具）、**AI 客户端一键写入向导**（Claude Desktop / Cursor / VS Code / Windsurf / Claude Code CLI）、**PBKDF2 + AES 加密/脱敏配置快照导入导出** 以及多节点并发 `/health` 毫秒级延迟心跳探测。

## [v3.4.2] — Continuous Dock-to-Pill Liquid Morph & Seamless Multi-Step Share Dialog Choreography

- **移动端底栏单壳连续浓缩形变（告别双组件上下断层）**：将四栏液态玻璃导航坞与收起态迷你指示条合并为**同一个圆角玻璃胶囊壳体**；向下滚动收起时，外层胶囊宽度从整栏平滑向中心收缩至 `86px`、高度从 `58px` 连续压扁至 `26px`，四栏文字图标向内微缩淡出，而当前激活的液态透镜则同步滑向正中凝聚为迷你胶囊内芯并浮现 `━ ∧` 展开手柄；点按或向上轻拂迷你胶囊时以弹簧曲线（`snappySpring`）从中心原地撑开复原。
- **「新建外网分享」多步与切模式全连贯过渡**：为分享向导弹窗引入外层 `AnimatedSize` 柔顺高度呼吸、第 1 步（选分享类型）↔ 第 2 步（填参数 / 选目录方式）的水平共享轴滑动（`PrismSharedAxisSwitcher`）以及底栏「生成分享链接」按钮的平滑显隐缩放；同时为四态模式（端口 / 单文件 / 文件夹 / 静态网页）目标区与触屏点选卡片补齐连续形变与按压回弹，全程在同一个 `28px` 弹窗内丝滑衔接。

## [v3.4.1] — 1:1 Finger-Locked Mobile Gestures & Edge-to-Edge Full-Bleed Stage

- **移动端双指示器 1:1 零延迟跟手（`0ms` 锁死指尖）**：
  - **二级设置页右滑返回胶囊（`setup-swipe-back-pill`）**：横向实时贴合上层详情页左侧切缝（`sheetLeft - 36px`），纵向实时跟随当前手指触摸高度（`_swipePointerY`），告别此前定死屏幕正中且右滑超 `26px` 即脱节卡顿的问题；当从 Android 系统左边缘（`< 28px`）触发原生灰底返回箭头时自动隐退避让，消除双指示器重叠。
  - **底部液态透镜导航坞（`_MobileMorphingJewelDock`）**：手指按住横向滑动期间透镜胶囊中心直接与指尖横坐标 1:1 同步锁死，消除弹簧阻尼带来的 `45–65ms` 拖尾滞后；松手或轻点切换时再交由柔顺弹簧自动吸附归位，并在左右两端圆弧封口处收窄横向拉伸，保证两侧 `4.0px` 同心间距严丝合缝。
- **消除移动端左右 `18px` 裁切留白墙与左上角缩放缺口**：
  - 将移动端主舞台水平内边距下沉至各独立页面内部，使 Tab 横向切换与二级页面视差右滑全程铺满 `0 .. 屏幕宽度` 无界过渡，彻底消除此前左右两侧 `18px` 垂直硬裁切（如左露半个「置」字、右切半个「`+` / 编辑」按钮）。
  - 移除二级页面右滑过程中的纵向微缩（`l2Scale`）与临时圆角，保持全高平直左侧细线边框与柔和投影，彻底消除顶栏 `< 返回` 下方交界处的暗色三角缺口。

## [v3.4.0] — Concentric Prism Brand Icon, Click-Origin Theme Ripple, Prism Windows Installer & Full macOS/Linux GUI Matrix

- **全新「同心折射棱镜（Concentric Refracted Prism）」全平台品牌图标**：摒弃原先繁杂的多层四角星+交叉杆圆点，采用深邃曜石靛蓝超椭圆玻璃底座（`#161838 → #090A16`）搭配双层互锁同心圆角菱形棱镜（前景纯白水晶环 + 后景星芒靛蓝折射光晕），从 `16px` 任务栏托盘到 `1024px` macOS Dock 均清晰锐利；新增 `scripts/sync_brand_icons.py` 一键同步桌面、托盘、Web Favicon/PWA、Web 加载动画、OAuth/分享网页、macOS、Linux 与 Android 全端 24 处资产。
- **指尖/光标精确落点主题水波纹切换**：`PrismThemeCrossFade` 最外层接入全局透传指针坐标捕获（覆盖页面、6 款主题色胶囊、明暗分段胶囊、顶栏下拉色板菜单与模态弹窗），点哪里就从哪里向外扩散圆环水波纹。
- **Windows 智能免 UAC 安装器重构为 Prism 画廊主题**：采用高 DPI 抗锯齿 GDI+ 与 Windows 11 原生圆角窗口（`DWMWCP_ROUND`），自动识别系统浅色/暗色外观并支持安装界面一键切换明暗，配备 `22px` 同心卡片、`13px` 内嵌路径栏、`999px` 雕塑感星芒靛蓝主胶囊按钮与圆角渐变进度条。
- **补全 macOS（Apple Silicon + Intel）与 Linux（x64 + ARM64）原生桌面 GUI 发布包**：
  - 新增 macOS `.dmg` 拖拽安装镜像与内置 `web_dashboard` / `agent-mcp` CLI 的完整 `.app` 包，配置数据自动存储于 `~/Library/Application Support/AgentMCP` 并解除非商店沙盒对本地 `:8000` 端口与子进程的限制。
  - 新增 Linux `x64` 与 `arm64` 原生 GTK3 桌面 GUI 压缩包（含 `install-desktop.sh` 桌面启动器安装脚本），应用内更新中心全平台精准匹配对应架构 GUI 安装包。
- **动态化 GitHub Release 标题与更新日志**：修复构建流水线此前硬编码旧版文案的问题，现自动从 `CHANGELOG.md` / Git 附注标签提取每次发版的真实标题与更新说明，同步写入 `version.json` 与 GitHub Releases 页面。

## [v3.3.0] — Prism Design System Rebrand, 2D Theme Engine & Windows 11 Tray Auto-Promotion

- **自主 Prism（星芒棱镜）设计系统重命名**：全面移除遗留 `claude_*` / `Claude*` / `Anthropic*` 代码与字体文件命名，升级为 `prism_theme.dart`、`prism_motion.dart` 与 `PrismSans` / `PrismSerif`。
- **「浅色/暗色 × 6 款主题色」双维色彩系统**：首项默认对齐星芒靛蓝（`#4F46E5` / `#818CF8`），另提供温润青玉、深海钴蓝、陶土暖珀、极光紫晶、曜石极简共 6 款高对比度主题色。
- **Windows 11 系统托盘自动置顶与胶囊弹层升级**：首次运行自动置顶任务栏托盘图标（告别折叠进 `^` 隐藏抽屉），标题栏新增收起到托盘按钮，并消除桌面与窄窗的重复返回按钮。

## [v3.2.1] — Zero-Jitter Pinned Desktop Header & Concentric Large-Radius Unification

- **桌面端滚动零抖动顶栏**：桌面模式固定 `48px` 顶栏与侧栏基准线，彻底消除滚轮上下翻动时的画面跳动。
- **全局同心大圆角与胶囊按钮统一**：建立 `28px` 弹窗 → `24px` 舞台卡片 → `14px` 内槽 → `999px` 胶囊按钮的同心几何层级。

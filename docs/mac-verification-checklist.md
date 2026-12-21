# Mac 上必须验证的项

本工程在 Windows 上编写，**没有经过编译与运行验证**。以下清单按优先级排列，逐项在 macOS + Xcode 上确认后再进入真机联调。

## A. 编译与工程可用性

- [ ] `open JwhApp.xcodeproj` 能正常打开，无「工程无法解析」提示。
- [ ] Scheme `JwhApp` 可见（共享 Scheme 已随工程提交）。
- [ ] `xcodebuild -project JwhApp.xcodeproj -scheme JwhApp -destination 'generic/platform=iOS Simulator' build` 通过（Debug）。
- [ ] Release 配置同样通过。
- [ ] `swift test`（在 `client/` 目录）通过，重点是 `HelloSignerTests.testSignatureMatchesDocumentedValue` 与服务端常量表的签名向量一致。
- [ ] 编译告警清点：预期只剩「缺少 AppIcon」类告警。

若 1、3 失败，优先检查 `JwhApp.xcodeproj/project.pbxproj`（手写文件），处理方式见 README「编译时可能遇到的坑」第 1 条。

## B. 模拟器可运行性

- [ ] 冷启动进入登录页（内置 `WebPages/login.html`），页面样式正常。
- [ ] 顶部状态条显示「未连接」；`WDA 未就绪」标签为橙色。
- [ ] 输入任意账号密码点「登录」→ 因无服务端，登录应失败并显示错误文案（不得崩溃）。
- [ ] 切到任务/提现/公告/客服四个 Tab，页面都能渲染，`window.Emm2Native` 存在（页面不报 `undefined`）。
- [ ] 页面调用白名单外的方法（可在 Safari 调试器手调）被拒绝，返回 `METHOD_NOT_ALLOWED`。

## C. 与服务端联调（本地 `Jwh.Communication`）

- [ ] 起服务端后，把 `AppConfig.gatewayURL` 指到实际地址（默认 `ws://127.0.0.1:10443/ws`），确认端点路径 `/ws` 与服务端一致。
- [ ] `DEVICE_LOGIN` 成功：`DEVICE_LOGIN_OK` 带回 `deviceId`/`deviceNo`/`deviceSecret`，服务端 `DeviceOnlineLog` 有上线记录。
- [ ] 登录连接回完即关闭，随后新连接 `HELLO` 成功（`seq` 从 1 开始，`HELLO_OK` 返回 `sessionToken`）。
- [ ] 服务端能验签通过（若返回 `AUTH_FAILED`，先比对签名串与 body 规范化，参考 `Scripts/verify-hello-vector.mjs`）。
- [ ] 心跳 10 秒一次，服务端 `HeartbeatHandler` 正常落库；`HEARTBEAT_ACK` 回来后顶部状态保持「在线」。
- [ ] 手动 kill 服务端进程 → 客户端进入「等待重连」，按 1/2/4/8/16/30 秒退避重连；恢复服务端后自动回「在线」。
- [ ] 服务端 `POST /admin/revoke/{deviceNo}`（需开启 `Admin:EndpointEnabled`）→ 客户端清本地凭证并回登录页。

## D. 真机（需要证书与 WDA）

- [ ] 真机签名安装成功（改 Bundle Identifier + 选 Team；参考方案 §8.7、§8.8）。
- [ ] 手动启动 WDA 后，`127.0.0.1:8100/status` 返回 `ready=true`，客户端状态条变「WDA 就绪」。
- [ ] `ctx.app.openUrl(https://xhslink.com/...)`：WDA 先把本 App 切到前台，`UIApplication.open` 后系统拉起小红书（`/wda/activeAppInfo` 显示 `com.xingin.discover`）并停在笔记详情页；打不开时脚本收到 `APP_LAUNCH_FAILED`（不得假成功）。
- [ ] `ctx.app.openUrl` 非 https 入参被拒绝（`APP_LAUNCH_FAILED`），且不会去探测本机其它 scheme。
- [ ] WDA 未启动时「开始任务」被拒绝并提示 `ENV_NOT_READY`（不应假装在线）。
- [ ] 画中画：开始任务后出现小窗、计时每秒走动；切到其它 App 仍可见；系统控件关闭后任务继续且回 App 有提示。
- [ ] 画中画不支持时降级为 App 内横幅，任务不受影响。
- [ ] 静音音频保活：锁屏 / 切后台 10 分钟，连接与计时仍在（方案 §8.4 要求 M0 验证长时间锁屏）。
- [ ] Keychain 行为：杀进程重启后仍能读到 `installationId` 与 `deviceSecret`；卸载重装保留（抹机才丢）。
- [ ] 相册权限：首次写入/读取时弹窗，拒绝后 `ctx.photos.permission()` 返回 `denied`。

## E. 任务主线（服务端实现 `TASK_*` 后逐项过）

服务端 `src/` 目前还没有 `TASK_PULL` / `TASK_ACCEPT` / `TASK_RESULT` 处理器（grep 只命中状态机与状态服务），下面几项必须与后端一起过。

- [ ] 放一份可执行脚本到 `Documents/Scripts/<scriptVersionId>/main.js`（或用 `Documents/Scripts/dev-override.js`），日志里能看到「使用开发覆盖脚本」告警。
- [ ] 点「开始任务」→ 客户端发 `TASK_PULL`；服务端回 `TASK_ASSIGN` 后客户端校验通过并发 `TASK_ACCEPT`。
- [ ] 服务端回 `TASK_ACCEPT_OK` 前**不得**执行脚本（可在脚本首行写 `ctx.log.info('start')` 对照日志时间）。
- [ ] 不回 `TASK_ACCEPT_OK` 时，客户端用同一 `attemptId` 重发 2 次后放弃并重新 `TASK_PULL`。
- [ ] 成功路径：`TASK_RESULT` 带 `success=true`、`completedRuns`（= 宿主计数）、`workUrl`（发布类必填）、`phase=finished`，且**不带** `evidence`。
- [ ] `completedRuns = 0` 却 `success()` 的脚本，服务端按 `RESULT_INVALID` 拒绝。
- [ ] 失败路径：`TASK_RESULT` 带业务 `failCode`、`evidence.screenshotTransferIds`、`sourceTransferId`、`logTransferId`、`evidenceMediaIds`。
- [ ] 服务端 `MEDIA_*` 未实现时：结果仍上报业务失败码，`metrics.evidenceIssues` 出现 `EVIDENCE_UPLOAD_FAILED`。
- [ ] 单元超时：宿主强杀脚本并报 `TASK_TIMEOUT`（脚本页面不动、WDA 卡死场景）。
- [ ] `RESULT_ACK` 不回：客户端按 2/4/8/16 秒退避重发 4 次，之后进待重发队列，重连后补发。
- [ ] 重复下发同一 `taskId + attemptId` 不会执行两次（日志「忽略重复下发的单元」）。
- [ ] `TASK_CANCEL` 中断执行：回 `TASK_CANCEL_ACK`，且**不**再补发 `TASK_RESULT`。
- [ ] 失败证据：截图是 JPEG（不是 PNG），控件树是 WDA `/source` 的 XML，日志文本覆盖执行前 10 分钟。
- [ ] `SCRIPT_SYNC` 本地命中：收到 S→C `SCRIPT_SYNC` 后直接回 `SCRIPT_ACK{ok=true}`，不再发起下载。
- [ ] `SCRIPT_SYNC` 本地缺失：客户端发 C→S `SCRIPT_SYNC`（`scriptVersionId`/`scriptCode`/`packageSha256`）按需拉取；服务端回 S→C `SCRIPT_SYNC` 后用 `MEDIA_PUSH(purpose=script)` 推包，脚本落 `Documents/Scripts/<versionId>/main.js`，并回一次 `SCRIPT_ACK{ok=true, verified=true}`。
- [ ] 同类型只留一个版本：连续同步两个 `scriptCode` 相同、版本不同的脚本，`Documents/Scripts/` 只剩新版本目录，`index.json` 只保留一条。
- [ ] `ctx.media.ensureLocal()`：服务端回 `MEDIA_PUSH` 后客户端先回 `MEDIA_READY{accept=true, offset}`，分片落 `Documents/Media/cache/<sha256>`；再次执行同一任务应直接命中缓存（日志「命中本地缓存」，不再发 `MEDIA_PULL` 传输）。
- [ ] 单元带 `mediaList` 时：`TASK_ACCEPT_OK` 之后先预取素材再启动脚本（日志顺序「准备素材」→「执行中」）；预取失败按 `MEDIA_NOT_READY` 上报并采集失败证据。
- [ ] 缓存命中回执：再次收到同一素材的 `MEDIA_PUSH` 时只回 `MEDIA_READY{accept=false, code=CACHED, offset=sizeBytes}`，服务端不再发分片与 `MEDIA_END`，客户端也不回 `MEDIA_RESULT`。
- [ ] 超限拒绝：声明大小超过用途上限时回 `MEDIA_READY{accept=false, code=MEDIA_TOO_LARGE}`，服务端停止发送。
- [ ] 断点续传：传输到一半断开（kill 服务端），重连后 `MEDIA_READY.offset > 0`，最终文件 SHA256 与 `MEDIA_END.sha256` 一致、大小与 `sizeBytes` 一致。
- [ ] 证据降级：断网执行一个失败单元 → `TASK_RESULT` 仍按业务失败码上报、`metrics.evidenceIssues` 含 `EVIDENCE_UPLOAD_FAILED`；`Documents/PendingEvidence/<taskId>-<attemptId>/` 保留证据；恢复网络并重连后自动补传，目录最终被清理。

## F. 必须补做（当前是占位，不属于「验证」而属于「实现」）

- [ ] 第三方账号校验（替换 `StubThirdPartyAuthProvider`）。
- [ ] 服务端 `MEDIA_*`（`MEDIA_PULL`/`MEDIA_PUSH`/`MEDIA_RESULT`）与 `SCRIPT_*` 处理器已实现，按附录 B.10/B.11 复核 `CACHED` 与 `SCRIPT_SYNC` 双向口径。
- [ ] 若脚本包实际是 zip/目录包，补解包逻辑（当前按 UTF-8 `main.js` 落盘）。
- [ ] 控件树原生解析与 `ctx.ui.find/waitFor/tap/type` 真实实现（方案 §7.4.1）。
- [ ] `webToken` 换取与续期；`/api/v1/*` 页面接口。
- [ ] `client.pip.enabled` 远端开关字段（需服务端 `HELLO_OK` 增加字段）。

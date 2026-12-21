# 九尾狐 iOS 客户端（工程骨架）

对应方案：[08-iOS客户端与安装部署.md](../docs/方案/08-iOS客户端与安装部署.md)、[07-脚本框架.md](../docs/方案/07-脚本框架.md)。

**当前状态：工程骨架，未在真机与模拟器上验证过。**
代码在 Windows 机器上编写，本机没有 Xcode / Swift 工具链，因此**没有产生任何编译或运行证据**。
所有「能编译」的结论都需要在 macOS 上按 [docs/mac-verification-checklist.md](docs/mac-verification-checklist.md) 复核。

## 目录结构

```
client/
├── JwhApp.xcodeproj/                 # Xcode 工程（手写 pbxproj，见下方「坑」）
│   └── xcshareddata/xcschemes/       # 共享 Scheme：JwhApp
├── JwhApp/
│   ├── App/                          # 入口、全局状态、环境装配
│   ├── Core/
│   │   ├── Network/                  # SocketClient（wss/ws、HELLO、心跳、seq、重连）
│   │   ├── Security/                 # KeychainStore、SecureStore、DeviceSnapshot
│   │   └── Logging/                  # ClientLogger（按天滚动 / 保留 3 天 / 03:00 清理）
│   ├── Features/
│   │   ├── Auth/                     # DEVICE_LOGIN（独立连接）+ 第三方校验占位
│   │   ├── Task/                     # 任务主线：接单握手、执行脚本、失败证据、TASK_RESULT
│   │   ├── WebView/                  # WebViewShell、NativeBridge（白名单 7 个方法）
│   │   └── PiP/                      # 画中画「任务进行中」浮窗
│   ├── Runtime/
│   │   ├── Wda/                      # 127.0.0.1:8100 会话封装（只调用，不启动 WDA）
│   │   ├── Media/                    # MediaUploader（上传）+ MediaDownloader（MEDIA_PULL/分片/续传/缓存）
│   │   ├── ScriptEngine/             # JavaScriptCore + ctx 能力对象 + 本地脚本缓存
│   │   └── KeepAlive.swift           # 静音音频保活
│   └── Resources/                    # Info.plist、内置页面 WebPages/
├── Sources/Emm2Core/                 # 平台无关协议层（信封/签名/seq/二进制帧/重连）
├── Tests/Emm2CoreTests/              # 单测：含方案 §5.4.2.2 签名固定向量
├── Package.swift                     # 让 Emm2Core 可在 macOS 上 `swift test`
├── Scripts/
│   ├── build.sh                      # macOS 上一条命令：xcodebuild + swift test
│   └── verify-hello-vector.mjs       # Node 复算 HELLO 签名向量（无 Xcode 也能跑）
└── docs/mac-verification-checklist.md
```

`Sources/Emm2Core/*.swift` 同时被 Xcode App target 直接编译（同一模块，无 `import`），
也作为 SwiftPM 包的库被单测引用，因此协议层只有一份实现。

## 环境要求

| 项 | 要求 |
|---|---|
| Xcode | 15.0 及以上（工程 `objectVersion = 56`，`compatibilityVersion = Xcode 14.0`） |
| iOS 部署目标 | 15.0（`IPHONEOS_DEPLOYMENT_TARGET = 15.0`） |
| Swift | 5 语言模式（`SWIFT_VERSION = 5.0`） |
| 真机 | iPhone 8 及以上；模拟器可跑 UI，但 PiP/WDA 行为不完整 |

## 打开与编译

```bash
# 1. 打开工程
open JwhApp.xcodeproj

# 2. 选一个 iOS 模拟器，Cmd+R 运行

# 3. 命令行编译（模拟器）
xcodebuild -project JwhApp.xcodeproj -scheme JwhApp \
  -destination 'generic/platform=iOS Simulator' build

# 4. 协议层单测（跑在 macOS 上）
swift test
```

也可以用 `Scripts/build.sh` 一次跑完 3 和 4。

## 连接配置

`JwhApp/App/AppConfig.swift` 里是编译期常量：

- `gatewayURL = ws://127.0.0.1:10443/ws`
  - 方案 §5.1 写的端点是 `wss://{host}:{port}/device`，而当前服务端（`src/Jwh.Communication/Program.cs`）把 WebSocket 映射在 **`/ws`**、默认监听 `10443`。客户端以服务端实现为准。
  - 生产环境改成 `wss://{host}:10443/ws`，并保留 TLS 1.2+ 要求。
- `webBaseURL = nil`：为 nil 时加载 App 内置页面（`Resources/WebPages`），仅用于没有服务端时的自测；
  服务端页面（10180 端口）就绪后把它设成 `https://{host}:10180`。

`Info.plist` 里 `NSAppTransportSecurity → NSAllowsLocalNetworking = true`，只放开本机明文访问（本机服务端与 WDA）。

## 已实现（可对照方案章节阅读）

| 模块 | 说明 |
|---|---|
| 帧编解码 | `Envelope`（v/type/id/ts/seq/ref/body）、ULID 26 位、未知字段忽略、未知指令回 `UNSUPPORTED_COMMAND` |
| HELLO 签名 | `HelloSigner`：`EMM2-AUTH\|deviceId\|installationId\|protocolVersion\|ts\|nonce\|seq\|sha256(body)`，HMAC key 为 `deviceSecret` Base64 解码后的原始字节 |
| seq 窗口 | `SequenceWindow`：与服务端 `SequenceWindow.cs` 同款规则（窗口 64、重复与过期丢弃） |
| 心跳 | 默认 10 秒、可被 `HELLO_OK.heartbeatMs` 覆盖；30 秒无 `HEARTBEAT_ACK` 主动重连 |
| 重连 | `ReconnectPolicy`：1/2/4/8/16 秒、之后固定 30 秒、±20% 抖动；鉴权失败连续 6 次停止 |
| 登录 | `DEVICE_LOGIN` 走独立连接，回完即关；随后新连接 `HELLO`（seq 从 1 重新开始） |
| 密钥与凭据 | Keychain（`kSecAttrAccessibleAfterFirstUnlock`）；账号密码仅在勾选「保存」时写入 |
| 本地日志 | `Logs/yyyy-MM-dd.log`，保留 3 天，每天 03:00 清理；密钥自动脱敏 |
| WebView 桥 | `window.Emm2Native.invoke` 白名单 7 个方法，来源校验、参数校验 |
| 页面事件 | `sessionChanged` / `taskStateChanged` / `noticeUpdated` / `balanceUpdated` |
| WDA | `WdaClient`：`/status`、`/session`、launch/activate/source/screenshot/tap/swipe/keys/getPasteboard；`ctx.app.openUrl` 另用 `/wda/activeAppInfo` 校验前台已切走 |
| 脚本引擎 | JavaScriptCore 独立串行队列；`ctx` 全量方法签名按 §7.4 注入，步数上限、取消检查 |
| 任务主线 | `TASK_PULL`/`TASK_ASSIGN` → 校验（WDA / 脚本缓存 / `runs ≤ 120`）→ `TASK_ACCEPT` + `TASK_ACCEPT_OK`（未收到就同 `attemptId` 重发，最多 2 次）→ 执行 → `TASK_RESULT` → `RESULT_ACK`（未确认就地退避重发 4 次，再进重连补发队列）→ 清理 → 再拉一条；「已开始且空闲」时另有 `TASK_PULL` 兜底轮询：基准 5 秒、空轮指数退避至 60 秒上限（拿到单元或停止任务即停） |
| 成功结果 | 只报完成状态：`plannedRuns`/`completedRuns`（宿主计数，`completeRun()` 幂等封顶）、`workUrl`（发布类 `TaskType 100/110/120` 必填）、`phase=finished`、`metrics`；`completedRuns = 0` 或发布类缺 `workUrl` 一律按 `RESULT_INVALID` |
| 失败结果 | 自动采集失败截图（WDA `/screenshot` → JPEG q80）+ 控件树（`/source`）+ 执行前 10 分钟日志文本，经 `MEDIA_BEGIN/END` 上传后带 `evidence` 与 `evidenceMediaIds` 上报；采集/上传失败只写 `metrics.evidenceIssues`，**不覆盖业务失败码** |
| 超时与取消 | 单元超时（`timeoutSec`，缺省 `runs × 60 + 180`）由宿主强杀并报 `TASK_TIMEOUT`；`TASK_CANCEL` 只回 `TASK_CANCEL_ACK`（终态归服务端），本端「停止任务」发 `TASK_STOP` 不重复报结果 |
| 失败码 | `FailureCodes` 按 §7.7.1 分「脚本可上报」与「宿主专用」两组，脚本传入宿主专用码或自由文本一律降级为 `SCRIPT_ERROR` |
| 脚本同步 | `SCRIPT_SYNC` 为双向指令（§5.3、附录 B.11）：客户端缺脚本时主动发 `SCRIPT_SYNC`（C→S，`scriptVersionId`/`scriptCode`/`packageSha256`）按需拉取，服务端回 `SCRIPT_SYNC`（S→C，带 `transferId`/`chunkSize`）后以 `MEDIA_PUSH(purpose=script)` 推脚本包；本地已有时收到 S→C 通知直接回 `SCRIPT_ACK{ok=true}`。SHA256 校验后落 `Documents/Scripts/<versionId>/`，**按 `scriptCode`（缺省按 `taskType`）只保留一个版本**并删除旧目录；`HELLO.scripts` 上报已装清单 |
| 素材下载 | 单元接受后、脚本启动前按 `mediaList` 预取（§7.5 第 2 步）；`ctx.media.ensureLocal/fetch` 也可按需触发 `MEDIA_PULL{taskId, items[{mediaId,sha256,offset}]}` → `MEDIA_PUSH` → `MEDIA_READY` → 分片 → `MEDIA_END` → SHA256 校验 → `MEDIA_RESULT`；缓存 `Media/cache/<sha256>`（TTL 7 天、2 GB 上限、按 mtime 淘汰）；`sha256 + 大小`命中时只回 `MEDIA_READY{accept=false, code=CACHED, offset=sizeBytes}` 跳过传输（服务端停止发送，不再回 `MEDIA_RESULT`）；预取失败按 `MEDIA_NOT_READY` 上报 |
| 断点续传 | 分片先落 `Media/partial/<key>.part`，重试/重连后按已落盘大小对 `chunkSize` 取整回 `MEDIA_READY.offset`；只有 `chunkSize` 与 `sha256` 与 sidecar 一致才复用，否则整包重来 |
| 证据降级 | 证据上传失败的文件**不删除**，转存 `Documents/PendingEvidence/<taskId>-<attemptId>/`（`manifest.json` 记用途/mime/次数）；重连立即补传、之后每 5 分钟重试，补齐或 7 天后清理；`TASK_RESULT` 不因证据失败阻塞，业务失败码不被覆盖 |
| 画中画 | `AVPictureInPictureController` + `AVSampleBufferDisplayLayer` 每秒一帧合成帧 |
| 保活 | 静音音频（`UIBackgroundModes: audio`） |
| 控件定位 | `ctx.ui.find/exists/waitFor/tap/type`：先用 WDA 元素接口（`accessibility id`/`name`/`predicate string`/`class chain`/`xpath`），失败回落到原生解析 `/source` 控件树；`tap` 在控件 frame 内缩 5% 随机取点，`point` 选择器兜底；元素句柄提供 `exists()/text()/tap()`，页面切换后 `exists()` 返回 false 需重新查 |
| 账号状态上报 | `ctx.account.report({platform, accountName, accountRef, loginStatus})` → 本地快照（`Documents/Accounts/accounts.json`）→ 变化时 2 秒合并发 `ACCOUNT_STATE`，每次 `HELLO_OK` 后补发最近一次快照，退出登录清空 |
| webToken | 登录/建连后原生用 `deviceSecret` 对 `EMM2-WEBTOKEN|deviceId|ts|nonce` 做 HMAC-SHA256，`POST /api/v1/web-token` 换取（10 分钟），剩余 <3 分钟 `POST /api/v1/web-token/refresh` 滑动续期并推 `sessionChanged`；令牌只在内存，退出登录即清空 |
| 公告 | `GET /api/v1/notices`（`Authorization: Bearer <webToken>`）；已读明细只在客户端本地（`Documents/Notices/read.json`）记录，页面「全部已读」调 `markNoticesRead` 回写原生，原生落盘后推 `noticeUpdated`；心跳 `hasPending` 也会触发刷新 |
| 今日累计时长 | `DailyRunTracker`：任务运行期间累计，按 `Asia/Shanghai` 业务日切分，落 `Documents/Stats/daily-run.json`；`getDeviceStatus`/`taskStateChanged` 下发 `todayRunSeconds`，任务页展示并本地每秒自增 |
| 页内跳转 | 桥接 `switchTab({tab})` 切原生标签页（任务页铃铛→公告、快捷入口→提现/客服），`AppState.selectedTab` 驱动 `TabView` |
| 版本号 | 不写死：`getSession`/`getAppInfo` 下发 `appVersion`/`appBuild`/`appVersionText`（来自 Info.plist 的 `MARKETING_VERSION`/`CURRENT_PROJECT_VERSION`），登录页与任务页均由此渲染 |

## 占位（**没有真正实现，按原样不能上线**）

| 位置 | 现状 |
|---|---|
| 第三方账号校验 | `StubThirdPartyAuthProvider`：不发网络请求，按登录名派生 `externalSubAccountId` |
| 脚本包格式 | 支持 **zip 包**（`ZipArchive` 原生解包，仅 store/deflate，≤2 MB、≤50 个文件，拒绝 `..`/绝对路径/符号链接）；按 `manifest.json` 的 `entry`（缺省 `main.js`）取入口，`platform` 必须是 `ios`，`minAppVersion` 高于当前版本拒装；求值时「其余 `.js`（库）在前、入口最后」在同一 JSContext 执行，入口若导出 `run(ctx)` 则由宿主调用一次。非 zip 的正文仍按 UTF-8 `main.js` 落盘；本地联调可用 `Documents/Scripts/dev-override.js`（有明确告警日志） |
| 证据上传的服务端侧 | 客户端 `MEDIA_*` 上传与降级队列均已实现，但服务端 `MEDIA_*` 处理器尚未实现，实际会走到 `EVIDENCE_UPLOAD_FAILED` 并进入待补传队列 |
| 余额/提现/客服 | 页面仍只做静态展示与占位提示，未接 `/api/v1/*`（公告已接，见上表） |
| 相册多选 | `ctx.ui.pickFromAlbum` 仍是占位（需要系统相册选择器的原生自动化，未做） |
| PiP 远端开关 | `client.pip.enabled` 在服务端 `HELLO_OK` 中还没有字段，目前只用本地缓存值 |
| 远程日志调取 | `CLIENT_LOG_FETCH` 只落本地文件并回 `CLIENT_LOG_RESULT`，日志文本上传未接通 |
| 画中画/保活 | 代码路径完整但**未在真机验证**；模拟器基本不支持 PiP |
| 纯 JS 死循环 | JavaScriptCore 无可中断接口，死循环时取消不生效，只能放弃上下文（方案 §7.5 已说明的有损兜底） |

## 待确认（与草案/服务端不一致或文档未定）

1. **`TASK_RESULT` / `TASK_ACCEPT` / `TASK_REJECT` 的字段名**：附录 B.2/B.3 给了 `TASK_RESULT` 全量字段，已按原文实现；
   `TASK_ACCEPT`（`taskId`/`attemptId`/`missingMedia`）与 `TASK_REJECT`（`taskId`/`attemptId`/`failCode`/`failReason`，
   已对齐服务端 `TaskRejectRequest`）文档只有文字描述没有报文样例，服务端改字段时需同步客户端。
2. **脚本按需拉取指令方向（已对齐）**：§5.3 将 `SCRIPT_SYNC` 定为**双向**——C→S 是按需拉取请求
   （`scriptVersionId`/`scriptCode`/`packageSha256`），S→C 是版本信息与推送声明（`transferId`/`chunkSize`/签名）；
   服务端回 `SCRIPT_SYNC` 后经 `MEDIA_PUSH(purpose=script)` 推包，客户端安装完成后回 `SCRIPT_ACK`（安装结果）。
   客户端不再用 `SCRIPT_ACK{needSync=true}` 当拉取信号。报文见附录 B.11。
3. **`CACHED` 回执形态（已对齐）**：命中本地缓存时**只回**
   `MEDIA_READY{transferId, accept=false, code=CACHED, offset=sizeBytes}`，服务端收到即停止发送；
   **不再回 `MEDIA_RESULT`**（该帧只用于 `MEDIA_END` 之后的校验结果）。报文见附录 B.10。
4. **脚本包正文格式与 `PackageSha256` 口径**：客户端已支持 zip 包（`manifest.json` + `entry` + 库文件）与历史单文件 UTF-8 正文；
   两种情况都要求 `SCRIPT_SYNC.PackageSha256` **等于实际推送字节的 SHA256**（与 `MEDIA_END.sha256` 一致），
   客户端把它写进 `package.sha256` 旁证并在每次执行前比对。
5. **`MEDIA_*` 超限/未知传输的错误码（已对齐）**：文件超过用途上限回 `MEDIA_READY{accept=false, code=MEDIA_TOO_LARGE}`
   （§5.10 新增 `MEDIA_TOO_LARGE`）；未知 `transferId`/无等待者回 `MEDIA_READY{accept=false, code=BAD_REQUEST}`；
   本地写入失败回 `INTERNAL_ERROR`。拒绝传输一律只回一帧 `MEDIA_READY`，不再补 `MEDIA_RESULT`。
6. **`MEDIA_PULL` 是否带 `attemptId`**：方案只写 `taskId` + `items`；本实现额外带了 `attemptId` 便于服务端定位尝试，
   服务端可忽略未知字段。
7. **`RequireWorkUrl` 来源（已对齐）**：`TASK_ASSIGN` 已带 `requireWorkUrl`（取自 `TaskTypeConfig.RequireWorkUrl` 快照），
   客户端优先用它；字段缺失时仍按 `TaskType ∈ {100,110,120}` 推断。
8. **`ctx.media.fetch(ref)` 的匹配依据（已对齐）**：附录 B.1 的 `mediaList` 只有 `mediaId`/`sha256`/`sizeBytes`/`mime`，
   没有 URL。`ref` 按「等于 `sha256`（64 位十六进制，忽略大小写）→ 等于 `mediaId` 文本 → 以 `/<mediaId>` 结尾」
   顺序匹配清单项（§7.4）；未命中回 `MEDIA_NOT_READY`。脚本不要拼 URL。
9. **`ctx.app.openUrl` 的实现口径**：只接受 `https`（方案 §7.4 不允许任意 scheme 探测）。脚本在后台执行时，
   先用 WDA `activate` 把本 App 切到前台，再调用 `UIApplication.open`，随后用 `/wda/activeAppInfo` 校验
   前台确实切到 `ctx.app.launch/activate` 指定的目标 App（脚本未先 launch 时退化为「不再是本 App」）；
   任一步失败返回 `APP_LAUNCH_FAILED`（WDA 自身不可用时返回 `WDA_NOT_READY`/`WDA_TIMEOUT`）。
   目标 App 是否被拉起取决于它的通用链接（Universal Link）登记情况——小红书需真机确认 `xhslink.com` /
   `www.xiaohongshu.com` 能直接进笔记页；若系统落到 Safari，`openUrl` 会报 `APP_LAUNCH_FAILED`（前台不是小红书）。

## 编译时可能遇到的坑

1. **手写 pbxproj**：工程文件是手写的，本地没有 Xcode 校验过。若 Xcode 打不开或报解析错误，
   请先确认 `project.pbxproj` 的花括号配对；也可以删掉 `JwhApp.xcodeproj` 用 Xcode 新建一个同名工程，
   再把 `JwhApp/` 与 `Sources/Emm2Core/` 拖进去（记得 `Resources/WebPages` 用「Create folder references」）。
2. **Signing**：`DEVELOPMENT_TEAM` 为空。**模拟器编译不需要签名**；真机需要在
   Signing & Capabilities 里选自己的 Team，并把 Bundle Identifier 改成自己的唯一值（默认 `com.jwh.emm2.client`）。
3. **Info.plist 路径**：`INFOPLIST_FILE = JwhApp/Resources/Info.plist`，且 `GENERATE_INFOPLIST_FILE = NO`。
   不要同时勾选「自动生成 Info.plist」，否则会重复。
4. **WebPages 是文件夹引用**：`WebPages` 在工程里是 folder reference（蓝色文件夹），
   整体拷贝进 bundle，所以代码里用 `subdirectory: "WebPages"` 取页面。若改成 group（黄色），路径要同步改。
5. **没有 AppIcon**：工程未包含 `Assets.xcassets`，编译只会警告图标缺失，不影响模拟器运行。
6. **PiP 在模拟器上大概率不可用**：`AVPictureInPictureController.isPictureInPictureSupported()` 会返回 false，
   此时浮动窗口降级为 App 内横幅（预期行为，不算 bug）。
7. **WDA 需要自己启动**：客户端只探测 `127.0.0.1:8100`，不会拉起 WDA（方案 §8.6）。

## 安全约定

- 仓库内**没有任何密钥、证书、口令**；`deviceSecret` 由服务端在登录响应下发，只落 Keychain。
- 账号密码只在用户勾选「保存用户名密码」时写入 Keychain，不写 `UserDefaults`、不落明文文件。
- 日志写入前会把已注册的密钥替换为 `***`。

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
- [ ] WDA 未启动时「开始任务」被拒绝并提示 `ENV_NOT_READY`（不应假装在线）。
- [ ] 画中画：开始任务后出现小窗、计时每秒走动；切到其它 App 仍可见；系统控件关闭后任务继续且回 App 有提示。
- [ ] 画中画不支持时降级为 App 内横幅，任务不受影响。
- [ ] 静音音频保活：锁屏 / 切后台 10 分钟，连接与计时仍在（方案 §8.4 要求 M0 验证长时间锁屏）。
- [ ] Keychain 行为：杀进程重启后仍能读到 `installationId` 与 `deviceSecret`；卸载重装保留（抹机才丢）。
- [ ] 相册权限：首次写入/读取时弹窗，拒绝后 `ctx.photos.permission()` 返回 `denied`。

## E. 必须补做（当前是占位，不属于「验证」而属于「实现」）

- [ ] 第三方账号校验（替换 `StubThirdPartyAuthProvider`）。
- [ ] 任务执行链路：`TASK_ACCEPT`/`TASK_ACCEPT_OK` 握手、`TaskRunner`、`TASK_RESULT`（含宿主计数 `completedRuns` 与 `workUrl`）。
- [ ] 二进制通道：素材拉取、失败截图（JPEG q80）与控件树、脚本包 `SCRIPT_SYNC`、日志上报。
- [ ] 控件树原生解析与 `ctx.ui.find/waitFor/tap/type` 真实实现（方案 §7.4.1）。
- [ ] `webToken` 换取与续期；`/api/v1/*` 页面接口。
- [ ] `client.pip.enabled` 远端开关字段（需服务端 `HELLO_OK` 增加字段）。

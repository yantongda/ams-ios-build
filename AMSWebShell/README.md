# ios/AMSWebShell —— AMS OA iOS 壳（WKWebView 骨架）

> 状态：**源码 + 可构建工程配置（`project.yml`），未编译验证**。
> 本机（Windows）无 Xcode，无法执行 `xcodebuild`——iOS 编译必须在 macOS 完成，这是苹果硬限制。
> 但**工程已可构建**：`project.yml`（XcodeGen）在 Mac/CI 上一条命令即可生成 `.xcodeproj` 并编译；
> 配置已通过 `tools/bin/check_mobile_configs.py` 结构校验（Info.plist 权限、Assets、target 全绿）。
>
> **工具链速查**（详见 `docs/三端构建工具链说明.md`）：
> ```bash
> # macOS：
> brew install xcodegen && cd ios/AMSWebShell && ./build_ios.sh
> # 任意平台（含 Windows）先做配置自检：
> python tools/bin/check_mobile_configs.py
> ```

## 1. 定位

AMS OA 三端软件容器的 iOS 薄壳：**一个全屏 WKWebView 承载 H5**，原生只提供设备能力桥、权限闸门与生命周期，不含任何原生业务页面。

- 入口 URL：`https://oa.tianbaoleyuan.cn/`
- 与 `ios/AMS`、`ios/AMSApp`（SwiftUI 原生 Tab 的另一套前端）**并存但互不引用**；按方案 v1.4 裁决 1，长期应退役原生页、以本壳为唯一 iOS 交付。
- 契约来源：`docs/三端软件容器_外设能力_方案与主理人裁决.md`（v1.4 冻结）

## 2. 文件清单

```
ios/AMSWebShell/
├── AMSWebShell/
│   ├── AmsWebShellApp.swift      SwiftUI App 入口 + UIViewControllerRepresentable 根视图
│   ├── AmsWebViewController.swift 全屏 WKWebView / AmsNative 通道 / WKUIDelegate / 导航白名单
│   ├── AmsBridgeHandler.swift     4 门面分发 + JS 回包转义 + 相机/录音/TTS 实现
│   └── Info.plist                 权限描述、后台 audio、ATS
└── README.md
```

## 3. 构建（macOS 上）

### 方式 A —— 一键（推荐，已内置）
```bash
brew install xcodegen            # 仅需一次
cd ios/AMSWebShell
./build_ios.sh                   # 生成 .xcodeproj + 构建模拟器 Debug（不签名）
./build_ios.sh --archive         # 真机/归档 Release（需先在 Xcode 配好签名 Team）
```
`build_ios.sh` 会：非 macOS 明确退出（退出码 2）→ 有 xcodegen 则由 `project.yml` 生成工程 → `xcodebuild` 构建。
在 Windows/Linux 上直接运行会提示"需要 macOS"并退出，不会假装构建成功。

### 方式 B —— 手动在 Xcode 里建工程（约 10 分钟）

1. Xcode → **File → New → Project → iOS → App**
   - Interface：**SwiftUI**
   - Language：**Swift**
   - Product Name：`AMSWebShell`；Bundle Identifier：`cn.tianbaoleyuan.ams.webshell`（与 project.yml 一致）
2. **Minimum Deployments 选 iOS 14.3**（WKWebView 的 `getUserMedia` 起步版本；低于此版本视频会议不可用）
3. 删除模板生成的 `AMSWebShellApp.swift`（同名冲突）与 `ContentView.swift`
4. 把本目录 `AMSWebShell/` 下 3 个 `.swift` 拖入工程（勾选 *Copy items if needed* + 目标 target）
5. **Info.plist 接入**（二选一，推荐 A）
   - A：Target → Build Settings → 搜索 `Info.plist File`，改为 `AMSWebShell/Info.plist`，并把 `Generate Info.plist File` 设为 **NO**
   - B：把本文件里的键**逐条合并**到 Xcode 自动生成的 Info.plist（Xcode 14+ 默认不生成物理文件时走 Info 面板逐项填写）
6. Target → Signing & Capabilities → 确认 **Background Modes → Audio**（对应 `UIBackgroundModes: audio`）
7. 无需任何第三方依赖（无 CocoaPods / SPM 包）

## 4. 4 门面实现状态

| 门面 | 状态 | 说明 |
|---|---|---|
| `queryStatus` | **真实** | `AVCaptureDevice.authorizationStatus(for: .video)`、`AVAudioApplication/AVAudioSession.recordPermission`、`PHPhotoLibrary.authorizationStatus`、`CLLocationManager.authorizationStatus`、摄像头硬件是否存在 → `{platform:'ios', capabilities, perms}` |
| `getCapabilityToken` | **mock（Phase 1）** | 本地生成 `ios-<uuid>` sessionId，**签发 TTL 60s**，回 `{sessionId, granted:true, expiresAt}`，**不含 token**。Phase 2 改为凭 `bindCode` + 设备证明向后端 `/api/device/capability-token` 换取，令牌由原生自持、零落盘。**媒体会话续命**：`audio.startRecord` 成功即把该 session 延到 600s（`mediaSessionTTLSeconds`），且 `audio.stopRecord` 对「确实在录」的情况免 session 校验——否则会出现「录 1 分钟以上，停止失败、麦克风不释放」 |
| `openMedia: camera.takePhoto` | **真实（真机）** | `AVCaptureSession` + `AVCapturePhotoOutput` → JPEG → 按 `maxEdge` 等比缩放 → base64。模拟器无设备，返回 `1003 UNSUPPORTED`，H5 回落到 `<input type=file capture>` |
| `openMedia: audio.startRecord` / `audio.stopRecord` | **真实** | `AVAudioRecorder`（AAC/m4a，44.1k 单声道），停止后读文件 → base64 + `durationMs`，临时文件立即删除 |
| `openMedia: speaker.speak` | **真实** | `AVSpeechSynthesizer` + `AVSpeechUtterance`，结束回调推送 `onSpeakFinish` 事件 |
| `closeMedia` | **真实** | 停机会话、停录音、停播报、吊销 sessionId |
| 其余 9 个 action（`pickFromAlbum` / `scanCode` / `playAudio` / `setVolume` / `setAudioRoute` / `stopSpeak` / `cancelRecord` / `getLevel` / `stopAudio`） | **TODO** | 统一回 `1003 UNSUPPORTED` + `detail: <action>`，H5 按能力位图降级 |

另有事件：`onAppLifecycle`（foreground/background）、`onSpeakFinish`。

### 4.1 与 H5 适配层（`h5/src/utils/ams-bridge.js` + `views/bridge-selfcheck.vue`）对齐的字段口径

| 场景 | H5 实际读法 | 本壳回包 |
|---|---|---|
| 能力位 | `!!caps.camera / mic / speaker / tts / webrtc`（**扁平布尔**） | `capabilities` 顶层就是 Bool；细项在 `capabilities.detail.*` |
| 权限态 | `perms.camera` / `perms.mic or perms.microphone` | 同时给 `mic` 与 `microphone` 两个键 |
| openMedia 入参 | `{ sessionId, action, params:{ source, maxEdge, text, lang, rate } }`（**业务参数嵌套一层**） | `nestedParams()` 同时兼容嵌套与摊平两种形状 |
| 拍照回包 | `data.base64`、`data.mime`、`data.mediaSessionId` | 顶层给 `base64` / `mime` / `mimeType` / `mediaSessionId` / `startedAt` |
| 录音回包 | `data.base64`、`data.durationMs` | 同上 + `byteSize` |

> 差异点已按 H5 实现为准调整：`capabilities` 不做嵌套（否则 `!!caps.camera` 把对象误判为 true），`mime` 与 `mimeType` 双写。

## 5. Info.plist 关键键

| 键 | 值 | 作用 |
|---|---|---|
| `NSCameraUsageDescription` | 现场拍照打卡… | 缺此项调用摄像头 **App 崩溃** |
| `NSMicrophoneUsageDescription` | 语音审批/会议… | 缺此项录音与 getUserMedia 崩溃 |
| `NSPhotoLibraryUsageDescription` | 报销凭证/附件… | 相册读取 |
| `NSPhotoLibraryAddUsageDescription` | 保存打卡照片… | 相册写入 |
| `NSLocationWhenInUseUsageDescription` | 考勤围栏… | 打卡定位 |
| `UIBackgroundModes` | `audio` | 会议/通话断后台续播 |
| `NSAppTransportSecurity.NSAllowsArbitraryLoads` | `false` | 只允许 https |
| `MinimumOSVersion` | `14.3` | getUserMedia 门槛 |

## 6. 桥契约（H5 侧已按此对接，本壳只负责对侧）

```js
// H5 → 原生
window.webkit.messageHandlers.AmsNative.postMessage({
  callbackId: 'c1', method: 'queryStatus', params: {}
})
// 原生 → H5（H5 自己实现 __amsInvokeCallback）
window.__amsInvokeCallback('c1', true, '{"platform":"ios",...}')
window.__amsInvokeCallback('c1', false, '{"code":1001,"message":"CAMERA_DENIED"}')
```

- `payloadJson` 由原生 `JSONSerialization` 序列化后再做 **单引号 JS 字面量转义**（`\\`、`'`、`\n`、`U+2028/2029` 全覆盖），见 `AmsBridgeHandler.swift` 的 `AmsJSBridgeScript.stringLiteral`。
- 身份口径：桥载荷只允许 `employee_no`，**禁止 BIGINT 代理键**（`sys_user.user_id` 万不可出现在回包/URL/文件名）。

## 7. 安全闸（已落在代码里，非注释）

| 闸 | 落点 |
|---|---|
| 精确 origin 白名单 | `AmsWebViewController.isTrusted(frameInfo:)`：`https` + host == `oa.tianbaoleyuan.cn` |
| 拒绝 iframe | 同上要求 `frameInfo.isMainFrame == true`，否则回 `1010 ORIGIN_REJECTED` |
| 只注册一个通道 | `userContentController.add(..., name: "AmsNative")`，无其他 handler |
| getUserMedia 闸门 | `webView(_:requestMediaCapturePermissionFor:...)` 按 origin + 主 frame 给 `.grant`/`.deny`，不持久化 |
| 导航劫持防护 | `decidePolicyFor`：非白名单 host 一律 `.cancel` 并交系统浏览器 |
| 入参/回包白名单 | 入参只读 `scene/capability/bindCode/origin/sessionId/action/...`；回包只构造已知键 |
| 不落盘 | 录音写完即删临时文件；token 不写 Keychain/文件/日志 |

## 8. 交给 iOS 原生工程师的下一步

1. 按第 3 节建工程 → 编译（**首次编译预计要修 0~5 处小问题，本骨架未过编译器**）
2. 真机验证 `queryStatus` 的 `perms` 在四种授权态（未决定/允许/拒绝/受限）下取值正确
3. 真机验证拍照：`maxEdge=1920` 下 base64 长度 ≈ 150~400KB，需确认 H5 → `/api/common/file/upload` 的大小与超时
4. 录音：确认 `closeMedia` 与退后台（`scenePhase == .background`）都会 `stop()`，避免后台持有麦克风（R4）
5. TTS：确认中文 voice 是否随系统下载（`AVSpeechSynthesisVoice(language: "zh-CN")` 为空时需引导用户下载语音包）
6. Phase 2：`getCapabilityToken` 接后端 + 内置 RS256 验签公钥（kid 轮转）、sessionId 一次性用后即焚
7. 补 `device.getLocation`（`CLLocationManager` + `isMocked` 判定）、`share.open`、`auth.logout`

## 9. 已知限制 / 未验证项

- **未编译、未真机运行**：Swift 语法按 5.9 书写，但未经 `swiftc` 校验，可能存在少量可空性/可用性告警。
- `PHPhotoLibrary.authorizationStatus(for: .readWrite)` 的 `.limited` 分支只用于 `pickFromAlbum` 预留，该 action 尚未实现。
- 事件名 `onAppLifecycle` 为壳层拟定，需与 H5 侧 `AmsBridge` 适配层（fe-bridge 交付）对齐后定稿。
- `UILaunchScreen` 用空 `UIColorName`，正式工程建议放一张启动图避免白屏。
- 无人脸比对/活体：按裁决 5，打卡走「现场采集 + 服务端存档 + 规则复核」，本壳不引入活体 SDK。

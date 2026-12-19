//
//  AmsBridgeHandler.swift
//  AMSWebShell
//
//  JS Bridge 分发与回包封装（未编译验证）。
//
//  数据形状（与 oa-api 冻结契约 v1.4 对齐）：
//    H5 → 原生：{ callbackId: String, method: String, params: Object }
//    原生 → H5：window.__amsInvokeCallback(callbackId, ok, payloadJson)
//                ok=true  payload = { ...业务数据 }            （H5 resolve）
//                ok=false payload = { code: Int, message, detail? }（H5 reject）
//
//  错误码（冻结）：0 OK / 1001 PERMISSION_DENIED / 1002 PERMISSION_RESTRICTED /
//                 1003 UNSUPPORTED / 1004 INVALID_PARAM / 1005 OS_ERROR /
//                 1006 TIMEOUT / 1007 CANCELLED / 1008 NOT_IN_FOREGROUND /
//                 1009 NO_STORAGE_SPACE / 1010 CAPABILITY_DENIED
//
//  安全约束（不可裁剪）：
//    - 入参只接受白名单键（scene / capability / bindCode / origin / sessionId / action / ...）
//    - 回包只产出白名单键（sessionId / granted / expiresAt / ...），绝不透传原生对象
//    - 不落盘、不打日志任何 token / 生物特征 / 录音内容
//    - 对外身份只用 employee_no，禁止 BIGINT 代理键
//

import Foundation
import UIKit
import WebKit
import AVFoundation
import CoreLocation
import Photos

// MARK: - 错误码

enum AmsErrorCode: Int {
    case ok = 0
    case permissionDenied = 1001
    case permissionRestricted = 1002
    case unsupported = 1003
    case invalidParam = 1004
    case osError = 1005
    case timeout = 1006
    case cancelled = 1007
    case notInForeground = 1008
    case noStorageSpace = 1009
    case capabilityDenied = 1010
}

// MARK: - JSON / JS 字符串转义

enum AmsJSON {

    /// 把 Swift 字典序列化成 JSON 文本（只用于回包，不做业务加工）。
    static func encode(_ object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object) else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

enum AmsJSBridgeScript {

    /// 把任意文本转成「可安全嵌入单引号 JS 字符串字面量」的形式。
    /// 这是三端最容易出 bug 的地方：payloadJson 里必然带中文与引号，
    /// 只做 \" 转义会在 `'...'` 里被截断，必须同时处理 \\ 与 ' 以及 U+2028/2029。
    static func stringLiteral(_ raw: String) -> String {
        var out = String()
        out.reserveCapacity(raw.count + 16)
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "\\":
                out += "\\\\"
            case "'":
                out += "\\'"
            case "\n":
                out += "\\n"
            case "\r":
                out += "\\r"
            case "\t":
                out += "\\t"
            case "\u{2028}":
                out += "\\u2028"
            case "\u{2029}":
                out += "\\u2029"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    /// 统一回包脚本
    static func callback(callbackId: String, ok: Bool, payloadJson: String) -> String {
        let id = stringLiteral(callbackId)
        let payload = stringLiteral(payloadJson)
        let flag = ok ? "true" : "false"
        return "window.__amsInvokeCallback('\(id)', \(flag), '\(payload)');"
    }

    /// 事件推送脚本
    static func emit(event: String, payloadJson: String) -> String {
        let name = stringLiteral(event)
        let payload = stringLiteral(payloadJson)
        return "window.__amsEmit('\(name)', '\(payload)');"
    }
}

// MARK: - 门面分发

final class AmsBridgeHandler {

    /// 当前活跃 WebView（事件推送用；WKWebView 由 VC 持有强引用）
    static weak var activeWebView: WKWebView?

    /// 只允许的主域（精确 host，不接受通配）
    static let allowedHost = "oa.tianbaoleyuan.cn"

    /// 签发 TTL（令牌级短时）
    static let issueTTLSeconds = 60

    /// 已建立媒体会话的存活期（录音/播报这类长动作，防「录 1 分钟以上停止失败」）
    static let mediaSessionTTLSeconds = 600

    private let probe = AmsPlatformProbe()
    private let sessions = AmsMediaSessionStore()
    private let camera = AmsCameraCapture()
    private let recorder = AmsAudioRecorder()
    private let speaker = AmsSpeaker()

    init() {
        speaker.onFinish = { [weak self] utteranceId in
            guard self != nil, !utteranceId.isEmpty else { return }
            AmsBridgeHandler.emit(event: "onSpeakFinish", payload: ["utteranceId": utteranceId])
        }
    }

    // MARK: 入口

    /// 已由 VC 完成 frameInfo / origin 校验后进入。
    func handle(callbackId: String, method: String, params: [String: Any]) {
        // 纵深防御：H5 传入的 origin 与白名单不一致直接拒绝（不信任任何一端）
        if let origin = params["origin"] as? String, !origin.isEmpty {
            guard origin == "https://\(AmsBridgeHandler.allowedHost)" else {
                replyFail(callbackId, code: .capabilityDenied, message: "ORIGIN_MISMATCH")
                return
            }
        } else if params["origin"] != nil {
            replyFail(callbackId, code: .invalidParam, message: "INVALID_ORIGIN")
            return
        }

        switch method {
        case "queryStatus":
            handleQueryStatus(callbackId: callbackId)
        case "getCapabilityToken":
            handleGetCapabilityToken(callbackId: callbackId, params: params)
        case "openMedia":
            handleOpenMedia(callbackId: callbackId, params: params)
        case "closeMedia":
            handleCloseMedia(callbackId: callbackId, params: params)
        default:
            replyFail(callbackId, code: .unsupported, message: "METHOD_NOT_IMPLEMENTED", detail: method)
        }
    }

    /// 外层（VC）判定来源不可信时统一回包：1010 CAPABILITY_DENIED
    func reject(callbackId: String, message: String) {
        replyFail(callbackId, code: .capabilityDenied, message: message)
    }

    // MARK: queryStatus

    private func handleQueryStatus(callbackId: String) {
        let cameraPerm = probe.cameraPermission()
        let micPerm = probe.microphonePermission()

        // H5 侧（h5/src/utils/ams-bridge.js + views/bridge-selfcheck.vue）读的是**扁平布尔位**：
        //   caps.camera / caps.mic / caps.speaker / caps.tts / caps.webrtc
        // 因此 capabilities 顶层必须是 Bool；细项放 detail，否则 `!!caps.camera` 会把对象误判为 true。
        let perms: [String: Any] = [
            "camera": cameraPerm,
            "microphone": micPerm,
            "mic": micPerm,          // 兼容 H5 的 perms.mic 键
            "speaker": "granted",
            "photoLibrary": probe.photoLibraryPermission(),
            "location": probe.locationPermission()
        ]

        let hasCamera = probe.hasBackCamera || probe.hasFrontCamera
        let cameraUsable = hasCamera && cameraPerm != "denied" && cameraPerm != "restricted"
        let micUsable = micPerm != "denied" && micPerm != "restricted"

        let capabilities: [String: Any] = [
            "apiLevel": 1,
            "camera": cameraUsable,
            "mic": micUsable,
            "speaker": true,
            "tts": true,
            // rtc.getUserMedia 仅在 iOS 14.3+ 的 WKWebView 成立；turnRelay 待 TURN 实测后置 true
            "webrtc": true,
            "detail": [
                "camera": [
                    "takePhoto": cameraUsable,
                    "frontCamera": probe.hasFrontCamera
                ],
                "mic": [
                    "record": micUsable,
                    "levelMeter": false,
                    "maxDurationSec": 600
                ],
                "speaker": [
                    "playAudio": false,
                    "tts": true,
                    "audioRoute": false
                ],
                "rtc": [
                    "webRTC": true,
                    "getUserMedia": true,
                    "turnRelay": false
                ],
                "limits": [
                    "maxUploadBytes": 19922944,
                    "chunkSizeBytes": 5242880
                ]
            ]
        ]

        replyOk(callbackId, payload: [
            "platform": "ios",
            "capabilities": capabilities,
            "perms": perms
        ])
    }

    // MARK: getCapabilityToken（Phase 1 原生本地 mock；不含任何 token 字段）

    private func handleGetCapabilityToken(callbackId: String, params: [String: Any]) {
        guard let scene = params["scene"] as? String, !scene.isEmpty else {
            replyFail(callbackId, code: .invalidParam, message: "MISSING_SCENE")
            return
        }
        let capability = (params["capability"] as? String) ?? "media"
        // Phase 1：bindCode 可空（原型不接 /api/device/capability-token）。
        // Phase 2：必填，原生凭 bindCode + 设备证明换 RS256 场景令牌并自持，绝不回传 H5。
        if let bindCode = params["bindCode"] as? String, bindCode.isEmpty {
            replyFail(callbackId, code: .invalidParam, message: "EMPTY_BIND_CODE")
            return
        }

        let session = sessions.issue(scene: scene, capability: capability, ttlSeconds: AmsBridgeHandler.issueTTLSeconds)
        replyOk(callbackId, payload: [
            "sessionId": session.sessionId,
            "granted": true,
            "expiresAt": session.expiresAt
        ])
    }

    // MARK: openMedia

    private func handleOpenMedia(callbackId: String, params: [String: Any]) {
        guard let action = params["action"] as? String, !action.isEmpty else {
            replyFail(callbackId, code: .invalidParam, message: "MISSING_ACTION")
            return
        }
        guard let sessionId = params["sessionId"] as? String, !sessionId.isEmpty else {
            replyFail(callbackId, code: .invalidParam, message: "MISSING_SESSION_ID")
            return
        }
        // 会话校验有一处必须放行的例外：录音是长动作，stopRecord 时 60s 签发 TTL 早已过期。
        // 只要原生手上确有活跃录音，就允许 stop（否则用户表现为「录 1 分钟以上，停止失败、麦克风不释放」）。
        // 录音成功时会把会话续命到 mediaSessionTTL（600s），正常路径不会走到这个例外。
        let sessionValid = sessions.contains(sessionId)
        let stopWithActiveRecording = (action == "audio.stopRecord") && recorder.isRecording
        guard sessionValid || stopWithActiveRecording else {
            // 会话不存在 / 已过期：一律按能力拒绝处理，H5 走降级
            replyFail(callbackId, code: .capabilityDenied, message: "TOKEN_INVALID")
            return
        }

        switch action {
        case "camera.takePhoto":
            capturePhoto(callbackId: callbackId, sessionId: sessionId, params: params)
        case "audio.startRecord":
            startRecord(callbackId: callbackId, sessionId: sessionId)
        case "audio.stopRecord":
            stopRecord(callbackId: callbackId, sessionId: sessionId)
        case "speaker.speak":
            speak(callbackId: callbackId, sessionId: sessionId, params: params)
        default:
            // 13 个 action 枚举里其余项（pickFromAlbum / scanCode / playAudio / setVolume …）本骨架未实现
            replyFail(callbackId, code: .unsupported, message: "ACTION_NOT_IMPLEMENTED", detail: action)
        }
    }

    /// H5 契约的 openMedia 入参是 `{ sessionId, action, params: {...} }`（业务参数在嵌套一层），
    /// 但早期调用方常直接摊平。两种形状都读，避免「静默用默认值」这种最难查的偏差。
    private func nestedParams(_ params: [String: Any]) -> [String: Any] {
        if let nested = params["params"] as? [String: Any] {
            return nested
        }
        return params
    }

    // MARK: closeMedia

    private func handleCloseMedia(callbackId: String, params: [String: Any]) {
        let mediaSessionId = (params["mediaSessionId"] as? String) ?? (params["sessionId"] as? String) ?? ""
        camera.stop()
        if recorder.isRecording {
            recorder.cancel()
        }
        speaker.stop()
        if !mediaSessionId.isEmpty {
            _ = sessions.remove(mediaSessionId)
        }
        replyOk(callbackId, payload: ["closed": true])
    }

    // MARK: - 摄像头（结构完整，依赖真机；模拟器会返回 1003）

    private func capturePhoto(callbackId: String, sessionId: String, params: [String: Any]) {
        let actionParams = nestedParams(params)
        let source = (actionParams["source"] as? String) ?? (params["source"] as? String) ?? "back"
        let position: AVCaptureDevice.Position = (source == "front") ? .front : .back
        let maxEdge: CGFloat = {
            if let v = actionParams["maxEdge"] as? Int { return CGFloat(v) }
            if let v = actionParams["maxEdge"] as? Double { return CGFloat(v) }
            return 1920
        }()

        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            runCapture(callbackId: callbackId, sessionId: sessionId, position: position, maxEdge: maxEdge)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if granted {
                        self.runCapture(callbackId: callbackId, sessionId: sessionId, position: position, maxEdge: maxEdge)
                    } else {
                        self.replyFail(callbackId, code: .permissionDenied, message: "CAMERA_DENIED")
                    }
                }
            }
        case .denied:
            replyFail(callbackId, code: .permissionDenied, message: "CAMERA_DENIED")
        case .restricted:
            replyFail(callbackId, code: .permissionRestricted, message: "CAMERA_RESTRICTED")
        @unknown default:
            replyFail(callbackId, code: .osError, message: "CAMERA_STATUS_UNKNOWN")
        }
    }

    private func runCapture(callbackId: String, sessionId: String, position: AVCaptureDevice.Position, maxEdge: CGFloat) {
        camera.capture(position: position, maxEdge: maxEdge) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let photo):
                // 回包字段与 H5 侧消费口径严格对齐：base64 / mime / mediaSessionId / startedAt
                self.replyOk(callbackId, payload: [
                    "action": "camera.takePhoto",
                    "mime": "image/jpeg",
                    "mimeType": "image/jpeg",
                    "base64": photo.base64,
                    "width": photo.width,
                    "height": photo.height,
                    "mediaSessionId": sessionId,
                    "startedAt": AmsClock.nowMillis(),
                    "capturedAt": AmsClock.nowMillis()
                ])
            case .failure(let error):
                let (code, message) = AmsCameraCapture.describe(error)
                self.replyFail(callbackId, code: code, message: message)
            }
        }
    }

    private func runCapture(callbackId: String, position: AVCaptureDevice.Position, maxEdge: CGFloat) {
        camera.capture(position: position, maxEdge: maxEdge) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let photo):
                self.replyOk(callbackId, payload: [
                    "action": "camera.takePhoto",
                    "mimeType": "image/jpeg",
                    "base64": photo.base64,
                    "width": photo.width,
                    "height": photo.height,
                    "capturedAt": AmsClock.nowMillis()
                ])
            case .failure(let error):
                let (code, message) = AmsCameraCapture.describe(error)
                self.replyFail(callbackId, code: code, message: message)
            }
        }
    }

    // MARK: - 录音

    private func startRecord(callbackId: String, sessionId: String) {
        let status = probe.microphonePermission()
        if status == "denied" {
            replyFail(callbackId, code: .permissionDenied, message: "MICROPHONE_DENIED")
            return
        }
        if status == "restricted" {
            replyFail(callbackId, code: .permissionRestricted, message: "MICROPHONE_RESTRICTED")
            return
        }
        if status == "undetermined" {
            // 首次录音必须由系统弹窗取同意；个保法要求单独同意由 H5 前置完成。
            probe.requestMicrophone { [weak self] granted in
                guard let self = self else { return }
                if granted {
                    self.beginRecording(callbackId: callbackId, sessionId: sessionId)
                } else {
                    self.replyFail(callbackId, code: .permissionDenied, message: "MICROPHONE_DENIED")
                }
            }
            return
        }
        beginRecording(callbackId: callbackId, sessionId: sessionId)
    }

    private func beginRecording(callbackId: String, sessionId: String) {
        do {
            let startedAt = try recorder.start()
            // 录音成功即把媒体会话续命到 600s：签发 TTL 仍是 60s（令牌级短时），
            // 但「已建立的媒体会话」按媒体生命周期计时，避免长录音在 stopRecord 时被判 TOKEN_INVALID。
            sessions.extend(sessionId, ttlSeconds: AmsBridgeHandler.mediaSessionTTLSeconds)
            replyOk(callbackId, payload: [
                "action": "audio.startRecord",
                "state": "recording",
                "mediaSessionId": sessionId,
                "startedAt": AmsClock.millis(from: startedAt)
            ])
        } catch {
            let message = AmsAudioRecorder.describe(error)
            replyFail(callbackId, code: .osError, message: message)
        }
    }

    private func stopRecord(callbackId: String, sessionId: String) {
        guard recorder.isRecording else {
            replyFail(callbackId, code: .invalidParam, message: "NO_ACTIVE_RECORDING")
            return
        }
        do {
            let audio = try recorder.stop()
            replyOk(callbackId, payload: [
                "action": "audio.stopRecord",
                "mime": audio.mimeType,
                "mimeType": audio.mimeType,
                "base64": audio.base64,
                "durationMs": audio.durationMs,
                "byteSize": audio.byteSize,
                "mediaSessionId": sessionId
            ])
        } catch {
            replyFail(callbackId, code: .osError, message: AmsAudioRecorder.describe(error))
        }
    }

    // MARK: - TTS

    private func speak(callbackId: String, sessionId: String, params: [String: Any]) {
        let actionParams = nestedParams(params)
        let text = (actionParams["text"] as? String) ?? (params["text"] as? String) ?? ""
        guard !text.isEmpty else {
            replyFail(callbackId, code: .invalidParam, message: "MISSING_TEXT")
            return
        }
        let language = (actionParams["lang"] as? String) ?? (params["lang"] as? String) ?? "zh-CN"
        let rate: Float = {
            if let v = actionParams["rate"] as? Float { return v }
            if let v = actionParams["rate"] as? Double { return Float(v) }
            return AVSpeechUtteranceDefaultSpeechRate
        }()
        let utteranceId = speaker.speak(text: text, language: language, rate: rate)
        replyOk(callbackId, payload: [
            "action": "speaker.speak",
            "speaking": true,
            "utteranceId": utteranceId,
            "lang": language,
            "mediaSessionId": sessionId
        ])
    }

    // MARK: - 回包

    private func replyOk(_ callbackId: String, payload: [String: Any]) {
        guard let json = AmsJSON.encode(payload) else {
            replyFail(callbackId, code: .osError, message: "PAYLOAD_ENCODE_FAILED")
            return
        }
        evaluate(AmsJSBridgeScript.callback(callbackId: callbackId, ok: true, payloadJson: json))
    }

    private func replyFail(_ callbackId: String, code: AmsErrorCode, message: String, detail: String? = nil) {
        var payload: [String: Any] = ["code": code.rawValue, "message": message]
        if let detail = detail { payload["detail"] = detail }
        guard let json = AmsJSON.encode(payload) else { return }
        evaluate(AmsJSBridgeScript.callback(callbackId: callbackId, ok: false, payloadJson: json))
    }

    private func evaluate(_ script: String) {
        DispatchQueue.main.async {
            guard let webView = AmsBridgeHandler.activeWebView else { return }
            webView.evaluateJavaScript(script) { _, error in
                if let error = error {
                    // 不打印 payload（可能含 base64 采集物），只记错误类型
                    NSLog("[AmsBridge] evaluateJavaScript failed: %@", error.localizedDescription)
                }
            }
        }
    }

    // MARK: 事件

    static func emit(event: String, payload: [String: Any]) {
        guard let json = AmsJSON.encode(payload) else { return }
        let script = AmsJSBridgeScript.emit(event: event, payloadJson: json)
        DispatchQueue.main.async {
            AmsBridgeHandler.activeWebView?.evaluateJavaScript(script, completionHandler: nil)
        }
    }
}

// MARK: - 时钟

enum AmsClock {

    static func nowMillis() -> Int {
        return Int(Date().timeIntervalSince1970 * 1000)
    }

    static func millis(from date: Date) -> Int {
        return Int(date.timeIntervalSince1970 * 1000)
    }
}

// MARK: - 媒体会话（一次性、短 TTL）

struct AmsMediaSession {
    let sessionId: String
    let scene: String
    let capability: String
    let expiresAt: Int
}

final class AmsMediaSessionStore {

    private var items: [String: AmsMediaSession] = [:]
    private let lock = NSLock()

    func issue(scene: String, capability: String, ttlSeconds: Int) -> AmsMediaSession {
        // 原型用 UUID 占位；Phase 2 由后端 /api/device/capability-token 签发 sessionId
        let sessionId = "ios-" + UUID().uuidString.lowercased()
        let session = AmsMediaSession(
            sessionId: sessionId,
            scene: scene,
            capability: capability,
            expiresAt: AmsClock.nowMillis() + max(ttlSeconds, 1) * 1000
        )
        lock.lock()
        pruneLocked()
        items[sessionId] = session
        lock.unlock()
        return session
    }

    func contains(_ sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked()
        guard let session = items[sessionId] else { return false }
        return session.expiresAt > AmsClock.nowMillis()
    }

    @discardableResult
    func remove(_ sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return items.removeValue(forKey: sessionId) != nil
    }

    /// 媒体会话续命：**只延长已存在的会话**，不在会话不存在时隐式创建
    /// （否则任何一次带任意 sessionId 的 stopRecord 都能「凭空造出」一个合法会话）。
    func extend(_ sessionId: String, ttlSeconds: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let existing = items[sessionId] else { return }
        items[sessionId] = AmsMediaSession(
            sessionId: existing.sessionId,
            scene: existing.scene,
            capability: existing.capability,
            expiresAt: AmsClock.nowMillis() + max(ttlSeconds, 1) * 1000
        )
    }

    /// 调用方必须已持锁
    private func pruneLocked() {
        let now = AmsClock.nowMillis()
        let expired = items.filter { $0.value.expiresAt <= now }.map { $0.key }
        for key in expired {
            items.removeValue(forKey: key)
        }
    }
}

// MARK: - 平台/权限探测

final class AmsPlatformProbe {

    private lazy var locationManager = CLLocationManager()

    var hasBackCamera: Bool {
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil
    }

    var hasFrontCamera: Bool {
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) != nil
    }

    func cameraPermission() -> String {
        return map(AVCaptureDevice.authorizationStatus(for: .video))
    }

    func microphonePermission() -> String {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted:
                return "granted"
            case .denied:
                return "denied"
            case .undetermined:
                return "undetermined"
            @unknown default:
                return "undetermined"
            }
        } else {
            switch AVAudioSession.sharedInstance().recordPermission {
            case .granted:
                return "granted"
            case .denied:
                return "denied"
            case .undetermined:
                return "undetermined"
            @unknown default:
                return "undetermined"
            }
        }
    }

    func requestMicrophone(completion: @escaping (Bool) -> Void) {
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        }
    }

    func photoLibraryPermission() -> String {
        // 只读探测：拍照走 AVCapture，不落相册，故 readWrite 仅用于 pickFromAlbum 预留
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized:
            return "granted"
        case .limited:
            return "limited"
        case .denied:
            return "denied"
        case .restricted:
            return "restricted"
        case .notDetermined:
            return "undetermined"
        @unknown default:
            return "undetermined"
        }
    }

    func locationPermission() -> String {
        switch locationManager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            return "granted"
        case .denied:
            return "denied"
        case .restricted:
            return "restricted"
        case .notDetermined:
            return "undetermined"
        @unknown default:
            return "undetermined"
        }
    }

    private func map(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized:
            return "granted"
        case .denied:
            return "denied"
        case .restricted:
            return "restricted"
        case .notDetermined:
            return "undetermined"
        @unknown default:
            return "undetermined"
        }
    }
}

// MARK: - 摄像头采集（AVCapturePhotoOutput）

/// 结构完整、按真机路径编写；模拟器无摄像头设备，configureIfNeeded 会抛 .deviceUnavailable，
/// 桥层转成 1003 UNSUPPORTED（H5 回落到 <input type=file capture>）。
final class AmsCameraCapture: NSObject, AVCapturePhotoCaptureDelegate {

    struct CapturedPhoto {
        let base64: String
        let width: Int
        let height: Int
    }

    enum CaptureFailure: Error {
        case deviceUnavailable
        case configurationFailed(String)
        case captureFailed(String)
    }

    private let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let sessionQueue = DispatchQueue(label: "cn.tianbaoleyuan.ams.webshell.camera")
    private var configuredPosition: AVCaptureDevice.Position = .unspecified
    private var pendingCompletion: ((Result<CapturedPhoto, CaptureFailure>) -> Void)?
    private var pendingMaxEdge: CGFloat = 1920

    static func describe(_ error: CaptureFailure) -> (AmsErrorCode, String) {
        switch error {
        case .deviceUnavailable:
            return (.unsupported, "CAMERA_UNAVAILABLE")
        case .configurationFailed(let reason):
            return (.osError, "CAMERA_CONFIG_FAILED: \(reason)")
        case .captureFailed(let reason):
            return (.osError, "CAMERA_CAPTURE_FAILED: \(reason)")
        }
    }

    /// 一次性拍照：配置 → capturePhoto → 缩放 → JPEG → base64 → 释放会话。
    func capture(position: AVCaptureDevice.Position,
                 maxEdge: CGFloat,
                 completion: @escaping (Result<CapturedPhoto, CaptureFailure>) -> Void) {
        pendingCompletion = completion
        pendingMaxEdge = CGFloat(max(320.0, min(4096.0, maxEdge)))

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            do {
                try self.configureIfNeeded(position: position)
                if !self.session.isRunning {
                    self.session.startRunning()
                }
                let settings = AVCapturePhotoSettings()
                // 前置无闪光灯，统一关闭避免 setFlashMode 越界
                settings.flashMode = .off
                self.photoOutput.capturePhoto(with: settings, delegate: self)
            } catch let failure as CaptureFailure {
                self.finish(.failure(failure))
            } catch {
                self.finish(.failure(.configurationFailed("\(error)")))
            }
        }
    }

    /// 释放摄像头（closeMedia / 退后台必须调用，避免后台持有摄像头）
    func stop() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            self.configuredPosition = .unspecified
        }
    }

    // MARK: 私有

    private func configureIfNeeded(position: AVCaptureDevice.Position) throws {
        if configuredPosition == position && !session.inputs.isEmpty {
            return
        }

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
            ?? AVCaptureDevice.default(for: .video) else {
            throw CaptureFailure.deviceUnavailable
        }

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            throw CaptureFailure.configurationFailed("input: \(error)")
        }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        // .photo 预设：单帧高质量，与打卡水印照片用途一致
        session.sessionPreset = .photo

        for existing in session.inputs {
            session.removeInput(existing)
        }
        guard session.canAddInput(input) else {
            throw CaptureFailure.configurationFailed("canAddInput=false")
        }
        session.addInput(input)

        if session.outputs.isEmpty {
            guard session.canAddOutput(photoOutput) else {
                throw CaptureFailure.configurationFailed("canAddOutput=false")
            }
            session.addOutput(photoOutput)
            photoOutput.isHighResolutionCaptureEnabled = false
        }

        configuredPosition = position
    }

    private func finish(_ result: Result<CapturedPhoto, CaptureFailure>) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            self.configuredPosition = .unspecified
            let completion = self.pendingCompletion
            self.pendingCompletion = nil
            DispatchQueue.main.async {
                completion?(result)
            }
        }
    }

    // MARK: AVCapturePhotoCaptureDelegate

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        if let error = error {
            finish(.failure(.captureFailed(error.localizedDescription)))
            return
        }
        guard let data = photo.fileDataRepresentation(),
              let image = UIImage(data: data) else {
            finish(.failure(.captureFailed("fileDataRepresentation=nil")))
            return
        }
        let scaled = AmsImageScaler.scale(image, maxEdge: pendingMaxEdge)
        guard let jpeg = scaled.jpegData(compressionQuality: 0.85) else {
            finish(.failure(.captureFailed("jpeg encode failed")))
            return
        }
        let photo64 = jpeg.base64EncodedString()
        finish(.success(CapturedPhoto(base64: photo64,
                                      width: Int(scaled.size.width),
                                      height: Int(scaled.size.height))))
    }
}

enum AmsImageScaler {

    /// 按最长边等比缩放；仅缩小不放大。
    static func scale(_ image: UIImage, maxEdge: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0, longest > maxEdge else { return image }
        let ratio = maxEdge / longest
        let target = CGSize(width: floor(image.size.width * ratio),
                            height: floor(image.size.height * ratio))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

// MARK: - 录音（AVAudioRecorder）

final class AmsAudioRecorder {

    struct RecordedAudio {
        let base64: String
        let durationMs: Int
        let byteSize: Int
        let mimeType: String
    }

    enum RecorderFailure: Error {
        case alreadyRecording
        case notRecording
        case sessionFailed(String)
        case fileReadFailed(String)
    }

    private var recorder: AVAudioRecorder?
    private var fileURL: URL?
    private var startedAt: Date?

    var isRecording: Bool {
        return recorder?.isRecording ?? false
    }

    static func describe(_ error: Error) -> String {
        guard let failure = error as? RecorderFailure else {
            return "AUDIO_OS_ERROR: \(error.localizedDescription)"
        }
        switch failure {
        case .alreadyRecording:
            return "ALREADY_RECORDING"
        case .notRecording:
            return "NO_ACTIVE_RECORDING"
        case .sessionFailed(let reason):
            return "AUDIO_SESSION_FAILED: \(reason)"
        case .fileReadFailed(let reason):
            return "AUDIO_FILE_READ_FAILED: \(reason)"
        }
    }

    func start() throws -> Date {
        if recorder != nil {
            throw RecorderFailure.alreadyRecording
        }

        let audioSession = AVAudioSession.sharedInstance()
        do {
            // playAndRecord + defaultToSpeaker：录音后立即可回放，避免听筒无声
            try audioSession.setCategory(.playAndRecord,
                                         mode: .default,
                                         options: [.defaultToSpeaker, .allowBluetooth])
            try audioSession.setActive(true, options: [])
        } catch {
            throw RecorderFailure.sessionFailed("\(error)")
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ams-voice-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44100.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]

        do {
            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.isMeteringEnabled = true
            rec.prepareToRecord()
            guard rec.record() else {
                throw RecorderFailure.sessionFailed("record() returned false")
            }
            recorder = rec
            fileURL = url
            startedAt = Date()
            return startedAt ?? Date()
        } catch let failure as RecorderFailure {
            throw failure
        } catch {
            throw RecorderFailure.sessionFailed("\(error)")
        }
    }

    /// 停止并返回 base64（H5 后续 POST /api/common/file/upload，原生不参与上传）。
    func stop() throws -> RecordedAudio {
        guard let rec = recorder else {
            throw RecorderFailure.notRecording
        }
        // currentTime 在 stop() 后归零，必须先取
        let recorderMillis = Int(rec.currentTime * 1000)
        let wallMillis = startedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
        rec.stop()
        recorder = nil
        startedAt = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])

        guard let url = fileURL else {
            throw RecorderFailure.fileReadFailed("url=nil")
        }
        fileURL = nil

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw RecorderFailure.fileReadFailed("\(error)")
        }
        try? FileManager.default.removeItem(at: url)

        return RecordedAudio(base64: data.base64EncodedString(),
                             durationMs: max(recorderMillis, wallMillis),
                             byteSize: data.count,
                             mimeType: "audio/m4a")
    }

    func cancel() {
        recorder?.stop()
        recorder = nil
        startedAt = nil
        if let url = fileURL {
            try? FileManager.default.removeItem(at: url)
        }
        fileURL = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}

// MARK: - TTS（AVSpeechSynthesizer，真实实现）

final class AmsSpeaker: NSObject, AVSpeechSynthesizerDelegate {

    private let synthesizer = AVSpeechSynthesizer()
    private var utteranceIds: [ObjectIdentifier: String] = [:]

    /// 播报自然结束回调（桥层转 onSpeakFinish 事件）
    var onFinish: ((String) -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(text: String, language: String, rate: Float) -> String {
        let utteranceId = UUID().uuidString
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
            ?? AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = min(max(rate, AVSpeechUtteranceMinimumSpeechRate),
                             AVSpeechUtteranceMaximumSpeechRate)
        utterance.volume = 1.0
        utteranceIds[ObjectIdentifier(utterance)] = utteranceId

        do {
            try AVAudioSession.sharedInstance().setCategory(.playback,
                                                            mode: .spokenAudio,
                                                            options: [.duckOthers])
            try AVAudioSession.sharedInstance().setActive(true, options: [])
        } catch {
            // 出声失败不阻塞回包，由 H5 的 toast/超时兜底
            NSLog("[AmsSpeaker] audio session activate failed: %@", error.localizedDescription)
        }

        synthesizer.speak(utterance)
        return utteranceId
    }

    func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    // MARK: AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didFinish utterance: AVSpeechUtterance) {
        let identifier = utteranceIds.removeValue(forKey: ObjectIdentifier(utterance)) ?? ""
        DispatchQueue.main.async { [weak self] in
            self?.onFinish?(identifier)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didCancel utterance: AVSpeechUtterance) {
        utteranceIds.removeValue(forKey: ObjectIdentifier(utterance))
    }
}

//
//  VoipPushManager.swift
//  AMSWebShell
//
//  PushKit + CallKit 接入（Swift 5.9 / iOS 14.3；本机无 Xcode，未编译验证）。
//
//  职责：
//    1. 注册 VoIP PushKit；拿到 device token 后 POST 到后端 /rtc/call/device-token
//    2. 收到 VoIP push（App 后台或被杀）立即用 CallKit 弹出系统来电 UI
//    3. CallKit 的接听/挂断/拒接 → WKWebView 通知 H5：window.__amsCallEvent(...)
//
//  边界：
//    - 真正通话（WebSocket + WebRTC）全部由 H5 负责，原生不做信令/媒体
//    - token 读取口径对齐 ams-project/ios/AMS/Services/APIClient.swift：
//      Keychain service = "com.ams.oa"，account = "jwt_token"；
//      API 基址与 H5 同域（https://oa.tianbaoleyuan.cn/api）
//    - 本 target 不引入 Alamofire / KeychainAccess（XcodeGen 无外部依赖），
//      故用 Security.framework + URLSession 复刻同一读取口径
//

import Foundation
import Combine
import UIKit
import WebKit
import PushKit
import CallKit
import AVFoundation
import Security

// MARK: - 配置（API 基址与 H5 同域 /api；token 读取口径对齐 APIClient.swift）

private enum AmsVoipAPIConfig {
    // 与 AmsShellConfig.startURL 同域名；H5 走 https://oa.tianbaoleyuan.cn/，API 前缀 /api
    static let baseURL = "https://oa.tianbaoleyuan.cn/api"
    static let deviceTokenPath = "/rtc/call/device-token"

    // Keychain(service: "com.ams.oa")["jwt_token"] —— 与 AuthManager/APIClient 相同
    static let keychainService = "com.ams.oa"
    static let tokenAccount = "jwt_token"
}

// MARK: - Manager

final class VoipPushManager: NSObject, ObservableObject {

    static let shared = VoipPushManager()

    private let provider: CXProvider
    private var pushRegistry: PKPushRegistry?
    private var isRegistered = false

    /// 冷启动时 H5 尚未加载：暂存事件脚本，待 WKWebView 就绪后补发
    private var pendingScripts: [String] = []

    /// callId ↔ UUID 映射 + 已接听集合（均由主线程访问）
    private var uuidByCallId: [String: UUID] = [:]
    private var callIdByUUID: [UUID: String] = [:]
    private var activeCallUUIDs = Set<UUID>()

    override init() {
        let configuration = CXProviderConfiguration(localizedName: "AMS OA")
        configuration.supportsVideo = true
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        provider = CXProvider(configuration: configuration)
        super.init()
        // 主线程回调，映射表无需加锁
        provider.setDelegate(self, queue: DispatchQueue.main)
    }

    /// App 启动即调用；重复调用安全。
    func registerIfNeeded() {
        guard !isRegistered else { return }
        isRegistered = true
        let registry = PKPushRegistry(queue: DispatchQueue.main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        pushRegistry = registry
    }

    /// H5 就绪后补发暂存事件（AmsShellEvents.attach / scenePhase active 时调用）
    func flushPendingEvents() {
        DispatchQueue.main.async {
            guard let webView = AmsBridgeHandler.activeWebView,
                  !self.pendingScripts.isEmpty else { return }
            let scripts = self.pendingScripts
            self.pendingScripts.removeAll()
            for script in scripts {
                webView.evaluateJavaScript(script, completionHandler: nil)
            }
        }
    }

    // MARK: CallKit → H5

    private func notifyH5(event: String, callId: String) {
        // 复用壳层已有的 JS 字面量转义，callId 含引号/中文也不会截断脚本
        let safeEvent = AmsJSBridgeScript.stringLiteral(event)
        let safeCallId = AmsJSBridgeScript.stringLiteral(callId)
        let script = "window.__amsCallEvent && window.__amsCallEvent({event:'\(safeEvent)', callId:'\(safeCallId)'});"
        DispatchQueue.main.async {
            if let webView = AmsBridgeHandler.activeWebView {
                webView.evaluateJavaScript(script, completionHandler: nil)
            } else {
                self.pendingScripts.append(script)
            }
        }
    }

    private func cleanup(_ uuid: UUID) {
        if let callId = callIdByUUID.removeValue(forKey: uuid) {
            uuidByCallId.removeValue(forKey: callId)
        }
        activeCallUUIDs.remove(uuid)
    }

    // MARK: Token 上报

    /// 缓存最近一次拿到的 device token：App 启动时 PushKit 先给 token（用户未登录），
    /// 登录后 H5 才有 JWT，故 token 需缓存并在 WebView 就绪/回前台时重试上报。
    private static var cachedDeviceToken: String?

    private func reportDeviceToken(_ token: String) {
        VoipPushManager.cachedDeviceToken = token
        // 先从 Keychain/UserDefaults 读；读不到再从 WebView sessionStorage 异步读后上报
        if let jwt = readAuthToken(), !jwt.isEmpty {
            sendDeviceToken(token, jwt: jwt)
        } else {
            readJwtFromWebView { [weak self] jwt in
                self?.sendDeviceToken(token, jwt: jwt)
            }
        }
    }

    /// WebView 就绪 / 回到前台时重试上报（此时 H5 已登录，sessionStorage 有 JWT）。
    func retryReportTokenIfNeeded() {
        guard let token = VoipPushManager.cachedDeviceToken else { return }
        readJwtFromWebView { [weak self] jwt in
            guard let jwt = jwt, !jwt.isEmpty else { return }
            self?.sendDeviceToken(token, jwt: jwt)
        }
    }

    private func sendDeviceToken(_ token: String, jwt: String?) {
        guard let url = URL(string: AmsVoipAPIConfig.baseURL + AmsVoipAPIConfig.deviceTokenPath) else {
            NSLog("[VoipPush] invalid API base URL")
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("iOS", forHTTPHeaderField: "X-Client-Type")
        if let jwt = jwt, !jwt.isEmpty {
            request.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
        }
        let body: [String: Any] = ["deviceToken": token, "deviceType": "IOS"]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [])

        URLSession.shared.dataTask(with: request).resume()
    }

    /// H5 的 JWT 存在 sessionStorage('ams_token')，原生需从 WebView 异步读取。
    private func readJwtFromWebView(_ completion: @escaping (String?) -> Void) {
        guard let webView = AmsBridgeHandler.activeWebView else {
            completion(nil)
            return
        }
        webView.evaluateJavaScript("sessionStorage.getItem('ams_token')") { result, _ in
            if let text = result as? String, !text.isEmpty {
                completion(text)
            } else {
                completion(nil)
            }
        }
    }

    /// 与 APIClient.buildHeaders() / AuthManager 的读取口径一致：
    /// Keychain(service: "com.ams.oa")["jwt_token"]；壳层共享场景下兼容 UserDefaults。
    private func readAuthToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: AmsVoipAPIConfig.keychainService,
            kSecAttrAccount as String: AmsVoipAPIConfig.tokenAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let token = String(data: data, encoding: .utf8), !token.isEmpty {
            return token
        }
        return UserDefaults.standard.string(forKey: AmsVoipAPIConfig.tokenAccount)
    }

    /// payload 里的 callId 等字段可能是 String 或 NSNumber，统一取字符串。
    private func stringValue(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
}

// MARK: - PKPushRegistryDelegate

extension VoipPushManager: PKPushRegistryDelegate {

    func pushRegistry(_ registry: PKPushRegistry,
                      didUpdate pushCredentials: PKPushCredentials,
                      for type: PKPushType) {
        guard type == .voIP else { return }
        let token = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        reportDeviceToken(token)
    }

    func pushRegistry(_ registry: PKPushRegistry,
                      didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType,
                      completion: @escaping () -> Void) {
        guard type == .voIP else { completion(); return }

        let dict = payload.dictionaryPayload
        let callId = stringValue(dict["callId"]) ?? UUID().uuidString
        let callerName = stringValue(dict["callerName"]) ?? "未知来电"
        let callType = stringValue(dict["callType"]) ?? "audio"

        // 同一 callId 的重复 push 不重复弹 UI
        if uuidByCallId[callId] != nil {
            completion()
            return
        }

        let uuid = UUID()
        uuidByCallId[callId] = uuid
        callIdByUUID[uuid] = callId

        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: callerName)
        update.hasVideo = (callType == "video")

        // iOS 13+ 必须在收到 push 后立即 report，否则被 Apple 拒绝
        provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            if let error = error {
                NSLog("[VoipPush] reportNewIncomingCall failed: %@", error.localizedDescription)
                self?.cleanup(uuid)
            }
            completion()
        }
    }

    func pushRegistry(_ registry: PKPushRegistry,
                      didInvalidatePushTokenFor type: PKPushType) {
        // token 失效后下次 didUpdate 会拿到新 token，无需额外动作。
    }
}

// MARK: - CXProviderDelegate

extension VoipPushManager: CXProviderDelegate {

    func providerDidReset(_ provider: CXProvider) {
        for uuid in Array(callIdByUUID.keys) {
            cleanup(uuid)
        }
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        let uuid = action.callUUID
        if let callId = callIdByUUID[uuid] {
            activeCallUUIDs.insert(uuid)
            notifyH5(event: "answer", callId: callId)
        }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        let uuid = action.callUUID
        if let callId = callIdByUUID[uuid] {
            // 未接听时结束 = 拒接；已接听后结束 = 挂断
            let event = activeCallUUIDs.contains(uuid) ? "end" : "decline"
            notifyH5(event: event, callId: callId)
            cleanup(uuid)
        }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        // CallKit 已激活音频会话，这里按通话场景配置 category / mode。
        do {
            try audioSession.setCategory(.playAndRecord,
                                         mode: .voiceChat,
                                         options: [.allowBluetooth, .defaultToSpeaker])
            try audioSession.setActive(true, options: [])
        } catch {
            NSLog("[VoipPush] audio session activate failed: %@", error.localizedDescription)
        }
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        do {
            try audioSession.setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            NSLog("[VoipPush] audio session deactivate failed: %@", error.localizedDescription)
        }
    }
}

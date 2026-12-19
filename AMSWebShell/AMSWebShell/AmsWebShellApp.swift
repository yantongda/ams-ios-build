//
//  AmsWebShellApp.swift
//  AMSWebShell
//
//  AMS OA 三端软件容器 —— iOS 壳（骨架，未编译验证）
//
//  定位：薄壳。只做「WebView 承载 + 设备能力桥 + 生命周期」，业务一律留在 H5。
//  契约：docs/三端软件容器_外设能力_方案与主理人裁决.md（v1.4 冻结）
//    - 注入对象名：AmsNative（WKScriptMessageHandler）
//    - H5 → 原生：window.webkit.messageHandlers.AmsNative.postMessage({callbackId, method, params})
//    - 原生 → H5：window.__amsInvokeCallback(callbackId, ok, payloadJson)
//    - 门面仅 4 个：getCapabilityToken / openMedia / closeMedia / queryStatus
//
//  注意：
//   1. 本文件仅为源码骨架，本机无 Xcode，未做过编译验证。
//   2. 身份对外只允许 employee_no，禁止 BIGINT 代理键出现在桥载荷 / URL / 文件名。
//

import SwiftUI
import UIKit

@main
struct AmsWebShellApp: App {

    /// 前后台切换由壳层统一收口：H5 侧只监听事件，不自行轮询。
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            // 根视图即一个全屏 WKWebView，无原生 Tab / 无原生业务页。
            AmsWebRootView()
                .ignoresSafeArea(edges: .bottom)
                .onChange(of: scenePhase) { newPhase in
                    AmsShellEvents.shared.scenePhaseDidChange(newPhase)
                }
        }
    }
}

// MARK: - SwiftUI ↔ UIKit 包装

/// 把 AmsWebViewController 包成 SwiftUI 视图，App 生命周期仍由 SwiftUI 管理。
struct AmsWebRootView: UIViewControllerRepresentable {

    func makeUIViewController(context: Context) -> AmsWebViewController {
        AmsWebViewController()
    }

    func updateUIViewController(_ uiViewController: AmsWebViewController, context: Context) {
        // 壳层无 SwiftUI → UIKit 的状态下发，留空。
    }
}

// MARK: - 壳层事件出口

/// 壳层 → H5 的事件出口（window.__amsEmit）。
/// 只发「事实」，不发业务语义；H5 收到后自行决定降级/提示。
final class AmsShellEvents {

    static let shared = AmsShellEvents()

    private weak var webView: AnyObject?

    private init() {}

    func attach(webView: AnyObject) {
        self.webView = webView
    }

    func scenePhaseDidChange(_ phase: ScenePhase) {
        let name: String
        switch phase {
        case .active:
            name = "foreground"
        case .inactive:
            name = "inactive"
        case .background:
            name = "background"
        @unknown default:
            name = "unknown"
        }
        // 事件名沿用 oa-api 契约里的 onNetworkStatus 同族命名风格：
        // TODO(原生工程师): H5 侧确认订阅名后再定稿，当前为 onAppLifecycle。
        AmsBridgeHandler.emit(event: "onAppLifecycle", payload: ["state": name])
    }
}

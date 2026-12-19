//
//  AmsWebViewController.swift
//  AMSWebShell
//
//  全屏 WKWebView 容器（未编译验证）。
//
//  职责（薄壳边界）：
//    1. 全屏加载 https://oa.tianbaoleyuan.cn/ ，不做任何原生业务页
//    2. 注册 JS 消息通道 AmsNative，做 origin / 顶层 frame / 参数形状校验
//    3. WKUIDelegate：getUserMedia 权限按 origin 决策、alert/confirm 回系统弹窗
//    4. 把 4 门面转交 AmsBridgeHandler
//
//  注意：WKWebView 的 getUserMedia（视频会议）需要 iOS 14.3+ 且页面为 https。
//

import UIKit
import WebKit

// MARK: - 壳层常量

enum AmsShellConfig {

    static let startURL = URL(string: "https://oa.tianbaoleyuan.cn/")!

    /// 精确 host 白名单（不接受子域、不接受 http）
    static let allowedHost = "oa.tianbaoleyuan.cn"
    static let allowedScheme = "https"

    /// 冻结契约：注入对象名固定 AmsNative
    static let bridgeName = "AmsNative"

    /// UA 追加：便于后端识别端类型（V96 设备上限按端区分）
    static var userAgentSuffix: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let osVersion = UIDevice.current.systemVersion
        return "AMSApp/\(version) (ios;\(osVersion))"
    }

    /// 文档启动即注入的最小运行时：只提供「壳信息 + 事件兜底」，
    /// __amsInvokeCallback 由 H5 自己实现（壳不覆盖业务回调）。
    static let bootstrapScript = """
    (function () {
      if (!window.__amsShellInfo) {
        window.__amsShellInfo = { platform: 'ios', bridge: 'AmsNative', apiLevel: 1 };
      }
      if (typeof window.__amsEmit !== 'function') {
        window.__amsEmit = function () { /* 壳事件在 H5 未注册时静默丢弃 */ };
      }
    })();
    """
}

// MARK: - 弱引用消息代理（避免 userContentController → self 的强引用环）

final class AmsWeakScriptMessageHandler: NSObject, WKScriptMessageHandler {

    private weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
        super.init()
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - 容器

final class AmsWebViewController: UIViewController {

    private var webView: WKWebView!
    private let bridge = AmsBridgeHandler()
    private var messageProxy: AmsWeakScriptMessageHandler?

    private lazy var offlineView: UIView = makeOfflineView()

    deinit {
        webView?.configuration.userContentController
            .removeScriptMessageHandler(forName: AmsShellConfig.bridgeName)
        webView?.stopLoading()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white
        setupWebView()
        loadStartURL()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        AmsBridgeHandler.activeWebView = webView
        AmsShellEvents.shared.attach(webView: webView)
    }

    // MARK: 构建

    private func setupWebView() {
        let config = WKWebViewConfiguration()

        // 媒体：内联播放 + 不需要用户手势即可自动播放（会议/提示音）
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = true

        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.applicationNameForUserAgent = AmsShellConfig.userAgentSuffix

        if #available(iOS 15.4, *) {
            config.preferences.isElementFullscreenEnabled = true
        }

        // 桥通道：只注册 AmsNative 一个名字，减少攻击面
        let proxy = AmsWeakScriptMessageHandler(delegate: self)
        config.userContentController.add(proxy, name: AmsShellConfig.bridgeName)
        config.userContentController.addUserScript(
            WKUserScript(source: AmsShellConfig.bootstrapScript,
                         injectionTime: .atDocumentStart,
                         forMainFrameOnly: true)
        )
        messageProxy = proxy

        let web = WKWebView(frame: .zero, configuration: config)
        web.uiDelegate = self
        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.isOpaque = false
        web.backgroundColor = .white
        web.translatesAutoresizingMaskIntoConstraints = false

        #if DEBUG
        if #available(iOS 16.4, *) {
            web.isInspectable = true
        }
        #endif

        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            web.topAnchor.constraint(equalTo: view.topAnchor),
            web.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        webView = web
        AmsBridgeHandler.activeWebView = web
    }

    private func loadStartURL() {
        offlineView.removeFromSuperview()
        var request = URLRequest(url: AmsShellConfig.startURL)
        request.timeoutInterval = 20
        request.cachePolicy = .useProtocolCachePolicy
        webView.load(request)
    }

    // MARK: 离线兜底（壳不承载业务，只提供重试）

    private func makeOfflineView() -> UIView {
        let container = UIView()
        container.backgroundColor = .white
        container.translatesAutoresizingMaskIntoConstraints = false

        let label = UILabel()
        label.text = "网络不可用，请检查网络后重试"
        label.textColor = UIColor.darkGray
        label.font = UIFont.systemFont(ofSize: 15)
        label.textAlignment = .center
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false

        let button = UIButton(type: .system)
        button.setTitle("重新加载", for: .normal)
        button.addTarget(self, action: #selector(handleRetry), for: .touchUpInside)
        button.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(label)
        container.addSubview(button)

        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: -20),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            button.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            button.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 16)
        ])
        return container
    }

    private func showOfflineOverlay() {
        guard offlineView.superview == nil else { return }
        view.addSubview(offlineView)
        NSLayoutConstraint.activate([
            offlineView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            offlineView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            offlineView.topAnchor.constraint(equalTo: view.topAnchor),
            offlineView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    @objc private func handleRetry() {
        loadStartURL()
    }

    // MARK: 校验

    /// origin 精确匹配 + 顶层 frame：iframe 一律拒绝（防白名单绕过）
    private func isTrusted(_ frameInfo: WKFrameInfo) -> Bool {
        let origin = frameInfo.securityOrigin
        return frameInfo.isMainFrame
            && origin.protocol == AmsShellConfig.allowedScheme
            && origin.host == AmsShellConfig.allowedHost
    }

    private func parseBody(_ body: Any) -> [String: Any]? {
        if let dict = body as? [String: Any] {
            return dict
        }
        // 兼容误用字符串的调用方：只做一次 JSON 解析，不做宽松兜底
        if let text = body as? String,
           let data = text.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
            return dict
        }
        return nil
    }
}

// MARK: - WKScriptMessageHandler（AmsNative）

extension AmsWebViewController: WKScriptMessageHandler {

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == AmsShellConfig.bridgeName else { return }
        guard let body = parseBody(message.body) else { return }
        guard let callbackId = body["callbackId"] as? String, !callbackId.isEmpty,
              let method = body["method"] as? String, !method.isEmpty else {
            // 形状不合格无法回包（缺少 callbackId），直接丢弃并只记文件名级日志
            NSLog("[AmsBridge] dropped malformed message")
            return
        }

        let params = body["params"] as? [String: Any] ?? [:]

        guard isTrusted(message.frameInfo) else {
            // 不可信来源（iframe / 非白名单 host）→ 1010 CAPABILITY_DENIED
            bridge.reject(callbackId: callbackId, message: "ORIGIN_REJECTED")
            return
        }

        bridge.handle(callbackId: callbackId, method: method, params: params)
    }
}

// MARK: - WKNavigationDelegate

extension AmsWebViewController: WKNavigationDelegate {

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }

        // about:blank / data: 由 WKWebView 内部产生（如新建 frame），放行
        if url.scheme == "about" || url.scheme == "data" {
            decisionHandler(.allow)
            return
        }

        let isTrustedHost = url.scheme == AmsShellConfig.allowedScheme
            && url.host == AmsShellConfig.allowedHost

        if isTrustedHost {
            decisionHandler(.allow)
            return
        }

        // 外域：一律不在壳内打开，交系统浏览器（防止壳被导航劫持后注入桥）
        decisionHandler(.cancel)
        if let scheme = url.scheme, ["http", "https", "tel", "mailto"].contains(scheme) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        // -999 是主动取消（例如导航到外域），不提示
        if nsError.code == NSURLErrorCancelled { return }
        showOfflineOverlay()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        offlineView.removeFromSuperview()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // 进程被杀（内存压力/崩溃）：壳层只重载入口，不尝试恢复 H5 内部状态
        loadStartURL()
    }
}

// MARK: - WKUIDelegate

extension AmsWebViewController: WKUIDelegate {

    /// getUserMedia 的原生闸门：只对白名单 origin + 顶层 frame 授权，
    /// 且不持久化（.grant 仅本次），与「一次性场景化授权」基线一致。
    @available(iOS 15.0, *)
    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let trusted = frame.isMainFrame
            && origin.protocol == AmsShellConfig.allowedScheme
            && origin.host == AmsShellConfig.allowedHost
        decisionHandler(trusted ? .grant : .deny)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "知道了", style: .default) { _ in
            completionHandler()
        })
        present(alert, animated: true, completion: nil)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            completionHandler(false)
        })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completionHandler(true)
        })
        present(alert, animated: true, completion: nil)
    }

    /// target=_blank：不放行新建 WKWebView（壳只承载一个受信页面），
    /// 站内链接就地打开，站外交系统浏览器。
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        if url.host == AmsShellConfig.allowedHost {
            webView.load(navigationAction.request)
        } else if let scheme = url.scheme, ["http", "https", "tel", "mailto"].contains(scheme) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
        return nil
    }
}

import ObjectiveC
import UIKit
import WebKit

/// Serves the bundled `OrcaTerminal` directory (HTML, xterm engine, Orca document JS,
/// CSS, and `.woff2` fonts) on a dedicated `adeck-terminal://local/` origin so WebGL,
/// `@font-face`, and `document.fonts.load` run identically to HTTPS with zero base64 bloat.
final class OrcaTerminalSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    static let scheme = "adeck-terminal"
    static let indexURL = URL(string: "\(scheme)://local/index.html")!

    private let readQueue = DispatchQueue(label: "dev.adeck.ios.orca-terminal.assets", qos: .userInitiated)
    private var liveTasks: [ObjectIdentifier: any WKURLSchemeTask] = [:]

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        liveTasks[key] = urlSchemeTask

        guard let url = urlSchemeTask.request.url,
              url.scheme == Self.scheme,
              let rootDir = Bundle.main.resourceURL?.appendingPathComponent("OrcaTerminal", isDirectory: true) else {
            fail(key)
            return
        }

        let rawPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let relativePath = rawPath.isEmpty ? "index.html" : rawPath
        let fileURL = rootDir.appendingPathComponent(relativePath).standardizedFileURL
        let standardizedRoot = rootDir.standardizedFileURL.path
        guard fileURL.path.hasPrefix(standardizedRoot) else {
            fail(key)
            return
        }

        let mimeType = Self.mimeType(for: fileURL.pathExtension.lowercased())
        readQueue.async { [weak self] in
            let data = try? Data(contentsOf: fileURL)
            DispatchQueue.main.async {
                guard let self, let task = self.liveTasks.removeValue(forKey: key) else { return }
                guard let data,
                      let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": mimeType,
                            "Content-Length": "\(data.count)",
                            "Cache-Control": "no-store",
                        ]
                      ) else {
                    task.didFailWithError(URLError(.resourceUnavailable))
                    return
                }
                task.didReceive(response)
                task.didReceive(data)
                task.didFinish()
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        liveTasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))
    }

    private func fail(_ key: ObjectIdentifier) {
        guard let task = liveTasks.removeValue(forKey: key) else { return }
        task.didFailWithError(URLError(.resourceUnavailable))
    }

    private static func mimeType(for ext: String) -> String {
        switch ext {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "woff2": return "font/woff2"
        case "txt": return "text/plain; charset=utf-8"
        default: return "application/octet-stream"
        }
    }
}

/// Port of Orca's `MobileWebShellKeyboardAccessory.swift`: strips WebKit's built-in
/// form accessory bar and suppresses WebKit's automatic keyboard scroll-shift so the
/// native SwiftUI dock owns keyboard avoidance cleanly.
@MainActor
enum OrcaWebViewKeyboardConfigurator {
    static func hideAccessoryBar(of webView: WKWebView) {
        guard let content = webView.scrollView.subviews.first(where: {
            String(describing: type(of: $0)).hasPrefix("WKContent")
        }) else { return }

        let base: AnyClass = type(of: content)
        let subclassName = "\(NSStringFromClass(base))_AdeckNoAccessory"
        let subclass: AnyClass
        if let existing = NSClassFromString(subclassName) {
            subclass = existing
        } else {
            guard let created = objc_allocateClassPair(base, subclassName, 0) else { return }
            let noAccessory: @convention(block) (AnyObject) -> UIView? = { _ in nil }
            let selector = #selector(getter: UIResponder.inputAccessoryView)
            if let method = class_getInstanceMethod(UIResponder.self, selector),
               let encoding = method_getTypeEncoding(method) {
                class_addMethod(created, selector, imp_implementationWithBlock(noAccessory), encoding)
                objc_registerClassPair(created)
                subclass = created
            } else {
                objc_disposeClassPair(created)
                return
            }
        }
        object_setClass(content, subclass)
    }

    static func ignoreKeyboardNotifications(in webView: WKWebView) {
        let names: [Notification.Name] = [
            UIResponder.keyboardWillShowNotification,
            UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardWillHideNotification,
            UIResponder.keyboardDidHideNotification,
            UIResponder.keyboardWillChangeFrameNotification,
            UIResponder.keyboardDidChangeFrameNotification,
        ]
        for name in names {
            NotificationCenter.default.removeObserver(webView, name: name, object: nil)
        }
    }
}

/// Weak proxy preventing `WKUserContentController` from retaining the WebView host.
private final class OrcaScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var host: OrcaTerminalWebViewHost?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        MainActor.assumeIsolated {
            host?.receiveScriptMessage(message)
        }
    }
}

/// Native host for one Orca xterm.js + WebGL `WKWebView` terminal instance.
/// Implements Orca's full message bridge, pre-`web-ready` command queue,
/// burst write coalescing with `write-parsed` parse-ack flow control,
/// foreground `ping`/`pong` liveness recovery, and WebContent process termination recovery.
@MainActor
final class OrcaTerminalWebViewHost: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let handlerName = "orcaTerminal"
    private static let webReadyTimeoutSeconds: TimeInterval = 6.0

    let terminalID: String
    let webView: WKWebView

    var onWebReady: ((TerminalCellBox?) -> Void)?
    var onCellBoxChange: ((TerminalCellBox) -> Void)?
    var onModesChanged: ((TerminalMirroredModes) -> Void)?
    var onScrolledUpChange: ((Bool) -> Void)?
    var onTerminalInput: ((String) -> Void)?
    var onTerminalTap: (() -> Void)?
    var onTerminalInteraction: (() -> Void)?
    var onSelectionModeChange: ((Bool) -> Void)?
    var onSelectionCopy: ((String) -> Void)?
    var onClipboardWrite: ((String) -> Void)?
    var onOpenURL: ((URL) -> Void)?
    var onHaptic: ((String) -> Void)?
    var onFontScaleChanged: ((Double) -> Void)?
    var onEngineError: ((String) -> Void)?
    var onRecoveredReload: (() -> Void)?

    private(set) var isWebReady = false
    private(set) var hasInitializedSnapshot = false
    private(set) var measuredCellBox: TerminalCellBox?
    private(set) var mirroredModes = TerminalMirroredModes()
    private(set) var isScrolledUp = false

    private let schemeHandler = OrcaTerminalSchemeHandler()
    private let messageProxy = OrcaScriptMessageProxy()
    private var pendingQueue = OrcaTerminalPendingMessageQueue()
    private var coalescer: TerminalWriteCoalescer!
    private var messageID = 0
    private var pendingPingID: Int?
    private var watchdogTask: Task<Void, Never>?
    private var currentFontScale: Double
    private var currentFontChoice: TerminalFontChoice
    private var interactionActive = true
    private var isReloadingForRecovery = false

    init(
        terminalID: String,
        fontScale: Double,
        fontChoice: TerminalFontChoice,
        shownAtMount: Bool
    ) {
        self.terminalID = terminalID
        self.currentFontScale = fontScale
        self.currentFontChoice = fontChoice

        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.setURLSchemeHandler(schemeHandler, forURLScheme: OrcaTerminalSchemeHandler.scheme)

        let bridgeScript = Self.makeBootstrapScript(
            textScale: fontScale,
            fontChoice: fontChoice,
            shown: shownAtMount
        )
        config.userContentController.addUserScript(
            WKUserScript(source: bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        let localizeScript = Self.makeLocalizedSelectionScript()
        config.userContentController.addUserScript(
            WKUserScript(source: localizeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )

        self.webView = WKWebView(frame: .zero, configuration: config)
        super.init()

        messageProxy.host = self
        config.userContentController.add(messageProxy, name: Self.handlerName)

        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.isOpaque = false
        webView.backgroundColor = TerminalThemePalette.backgroundUIColor
        webView.scrollView.backgroundColor = TerminalThemePalette.backgroundUIColor
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.minimumZoomScale = 1.0
        webView.scrollView.maximumZoomScale = 1.0
        webView.scrollView.bouncesZoom = false

        OrcaWebViewKeyboardConfigurator.hideAccessoryBar(of: webView)
        OrcaWebViewKeyboardConfigurator.ignoreKeyboardNotifications(in: webView)

        coalescer = TerminalWriteCoalescer { [weak self] data, ackID in
            self?.postCommand([
                "type": "write",
                "data": data,
                "ackId": ackID,
            ], kind: .write)
        }

        armWebReadyWatchdog()
        webView.load(URLRequest(url: OrcaTerminalSchemeHandler.indexURL))
    }

    func teardown() {
        watchdogTask?.cancel()
        watchdogTask = nil
        coalescer.clear()
        pendingQueue.clear()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
    }

    // MARK: - Outbound commands to Orca terminal document

    func applySnapshot(
        _ text: String,
        cols: Int,
        rows: Int,
        preserveScroll: Bool,
        viewportSize: CGSize
    ) {
        coalescer.clear()
        hasInitializedSnapshot = true
        var payload: [String: Any] = [
            "type": "init",
            "cols": cols,
            "rows": rows,
            "initialData": text,
            "terminalTheme": TerminalThemePalette.xtermThemePayload,
            "fontScale": currentFontScale,
            "fontStyle": currentFontChoice.fontStylePayload,
            "preserveScroll": preserveScroll,
            "scrollbackRows": 5000,
        ]
        if viewportSize.width > 0 && viewportSize.height > 0 {
            payload["frame"] = [
                "width": Double(viewportSize.width),
                "height": Double(viewportSize.height),
            ]
        }
        postCommand(payload, kind: .`init`)
    }

    func writeDelta(_ text: String) {
        guard !text.isEmpty else { return }
        coalescer.write(text)
    }

    func markInteractive() {
        coalescer.markInteractive()
    }

    func resize(cols: Int, rows: Int, viewportSize: CGSize) {
        coalescer.flushNow()
        var payload: [String: Any] = [
            "type": "reflow",
            "cols": cols,
            "rows": rows,
        ]
        if viewportSize.width > 0 && viewportSize.height > 0 {
            payload["frame"] = [
                "width": Double(viewportSize.width),
                "height": Double(viewportSize.height),
            ]
        }
        postCommand(payload, kind: .other)
    }

    func setFontScale(_ scale: Double) {
        guard abs(scale - currentFontScale) > 0.001 else { return }
        currentFontScale = scale
        postCommand(["type": "set-font-scale", "fontScale": scale], kind: .other)
    }

    func setFontChoice(_ choice: TerminalFontChoice) {
        guard choice != currentFontChoice else { return }
        currentFontChoice = choice
        postCommand(["type": "set-font-style", "fontStyle": choice.fontStylePayload], kind: .other)
    }

    func setInteractionActive(_ active: Bool) {
        guard interactionActive != active else { return }
        interactionActive = active
        if isWebReady {
            sendImmediately(["type": "set-interaction-active", "active": active])
        }
    }

    func scrollToBottom() {
        coalescer.flushNow()
        postCommand(["type": "scroll-to-bottom"], kind: .other)
    }

    func resetZoom() {
        postCommand(["type": "reset-zoom"], kind: .other)
    }

    func cancelSelection() {
        postCommand(["type": "cancel-select"], kind: .other)
    }

    func selectAll() {
        postCommand(["type": "do-select-all"], kind: .other)
    }

    func clearBuffer() {
        coalescer.clear()
        hasInitializedSnapshot = false
        postCommand(["type": "clear"], kind: .clear)
    }

    /// Orca iOS foreground recovery: iOS can preserve the native WKWebView while discarding
    /// its JS state or GPU backing store. Ping the retained document and reload if it fails
    /// to answer within the watchdog window.
    func prepareForForegroundRecovery() {
        guard isWebReady else {
            if watchdogTask == nil {
                reloadEngine()
            }
            return
        }
        isWebReady = false
        armWebReadyWatchdog(reloadsOnTimeout: true)
        pendingPingID = sendImmediately(["type": "ping"])
    }

    private var recentProcessTerminations: [Date] = []
    private var webglDisabledForStability = false

    func reloadEngine() {
        resetReadiness(forRecovery: true)
        if webglDisabledForStability {
            webView.configuration.userContentController.addUserScript(WKUserScript(
                source: "window.__orcaTerminalWebgl = false;",
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }
        webView.load(URLRequest(url: OrcaTerminalSchemeHandler.indexURL))
    }

    // MARK: - Internal command transport

    private func postCommand(
        _ payload: [String: Any],
        kind: OrcaTerminalPendingMessageQueue.MessageKind
    ) {
        if !isWebReady {
            pendingQueue.enqueue(payload, kind: kind)
            return
        }
        _ = sendImmediately(payload)
    }

    @discardableResult
    private func sendImmediately(_ payload: [String: Any]) -> Int {
        messageID += 1
        let assignedID = messageID
        var stamped = payload
        stamped["id"] = assignedID
        guard let data = try? JSONSerialization.data(withJSONObject: stamped),
              let json = String(data: data, encoding: .utf8) else {
            return assignedID
        }
        webView.callAsyncJavaScript(
            "if (typeof globalThis.__adeckDeliver === 'function') { globalThis.__adeckDeliver(m); }",
            arguments: ["m": json],
            in: nil,
            in: .page
        ) { _ in }
        return assignedID
    }

    private func confirmWebReady(notifyReady: Bool) {
        pendingPingID = nil
        isWebReady = true
        watchdogTask?.cancel()
        watchdogTask = nil

        _ = sendImmediately(["type": "set-interaction-active", "active": interactionActive])
        _ = sendImmediately(["type": "set-theme", "terminalTheme": TerminalThemePalette.xtermThemePayload])
        _ = sendImmediately(["type": "set-chrome", "chrome": TerminalThemePalette.selectionChromePayload])

        let hadOverflow = pendingQueue.overflowedWrites
        let queued = pendingQueue.drain()
        for command in queued {
            _ = sendImmediately(command)
        }

        if notifyReady {
            onWebReady?(measuredCellBox)
            if isReloadingForRecovery || hadOverflow {
                isReloadingForRecovery = false
                onRecoveredReload?()
            }
        }
    }

    private func resetReadiness(forRecovery: Bool) {
        isWebReady = false
        pendingPingID = nil
        hasInitializedSnapshot = false
        measuredCellBox = nil
        pendingQueue.clear()
        coalescer.clear()
        if forRecovery {
            isReloadingForRecovery = true
        }
        armWebReadyWatchdog()
    }

    private func armWebReadyWatchdog(reloadsOnTimeout: Bool = false) {
        watchdogTask?.cancel()
        let timeoutNanos = UInt64(Self.webReadyTimeoutSeconds * 1_000_000_000)
        watchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanos)
            guard !Task.isCancelled, let self, !self.isWebReady else { return }
            if reloadsOnTimeout {
                self.reloadEngine()
            } else {
                self.onEngineError?(String(localized: "Terminal renderer did not respond in time."))
            }
        }
    }

    // MARK: - Inbound notifications from Orca terminal document

    fileprivate func receiveScriptMessage(_ message: WKScriptMessage) {
        guard let body = message.body as? String,
              let data = body.data(using: .utf8),
              let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = msg["type"] as? String else { return }

        switch type {
        case "web-ready":
            if let cellBox = Self.parseCellBox(msg["cellBox"]) {
                measuredCellBox = cellBox
            }
            confirmWebReady(notifyReady: true)

        case "pong":
            if let pingID = msg["pingId"] as? Int, pingID == pendingPingID {
                confirmWebReady(notifyReady: false)
            }

        case "ready":
            break

        case "write-parsed":
            if let ackID = msg["ackId"] as? Int {
                coalescer.ackParsed(ackID)
            }

        case "cell-box":
            if let cellBox = Self.parseCellBox(msg["cellBox"]) {
                measuredCellBox = cellBox
                onCellBoxChange?(cellBox)
            }

        case "modes":
            let modes = TerminalMirroredModes(
                bracketedPasteMode: (msg["bracketedPasteMode"] as? Bool) ?? false,
                altScreen: (msg["altScreen"] as? Bool) ?? false,
                mouseTrackingMode: (msg["mouseTrackingMode"] as? String) ?? "none",
                sgrMouseMode: (msg["sgrMouseMode"] as? Bool) ?? false,
                sgrMousePixelsMode: (msg["sgrMousePixelsMode"] as? Bool) ?? false,
                applicationCursorKeysMode: (msg["applicationCursorKeysMode"] as? Bool) ?? false,
                kittyKeyboardFlags: (msg["kittyKeyboardFlags"] as? Int) ?? 0,
                modifyOtherKeys: (msg["modifyOtherKeys"] as? Int) ?? 0
            )
            if modes != mirroredModes {
                mirroredModes = modes
                onModesChanged?(modes)
            }

        case "scrolled-up":
            let scrolledUp = (msg["scrolledUp"] as? Bool) ?? false
            if isScrolledUp != scrolledUp {
                isScrolledUp = scrolledUp
                onScrolledUpChange?(scrolledUp)
            }

        case "terminal-input":
            if interactionActive, let bytes = msg["bytes"] as? String, !bytes.isEmpty {
                coalescer.markInteractive()
                onTerminalInput?(bytes)
            }

        case "terminal-tap", "terminal-file-tap":
            if interactionActive {
                onTerminalTap?()
            }

        case "terminal-interaction":
            if interactionActive {
                onTerminalInteraction?()
            }

        case "set-select-mode":
            let enabled = (msg["enabled"] as? Bool) ?? false
            onSelectionModeChange?(enabled)

        case "selection":
            if let text = msg["text"] as? String, !text.isEmpty {
                onSelectionCopy?(text)
            }

        case "clipboard-write":
            if let text = msg["text"] as? String {
                onClipboardWrite?(text)
            }

        case "open-url":
            if let raw = msg["url"] as? String,
               let url = URL(string: raw),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                onOpenURL?(url)
            }

        case "haptic":
            if let kind = msg["kind"] as? String {
                onHaptic?(kind)
            }

        case "font-scale-changed":
            if let scale = msg["fontScale"] as? Double, scale > 0 {
                currentFontScale = scale
                onFontScaleChanged?(scale)
            }

        case "error":
            if (msg["fatal"] as? Bool) != false {
                onEngineError?(String(localized: "The terminal renderer encountered an unexpected error. Tap Reload to restore your session."))
            }

        default:
            break
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.request.url?.scheme == OrcaTerminalSchemeHandler.scheme {
            decisionHandler(.allow)
            return
        }
        if navigationAction.navigationType == .linkActivated,
           let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            onOpenURL?(url)
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled else { return }
        onEngineError?(error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled else { return }
        onEngineError?(error.localizedDescription)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Jetsam terminated the WebContent process while backgrounded or under memory pressure.
        // Fall back from WebGL to Canvas/DOM if repeated terminations happen within 30 seconds.
        let now = Date()
        recentProcessTerminations = recentProcessTerminations.filter { now.timeIntervalSince($0) < 30 }
        recentProcessTerminations.append(now)
        if recentProcessTerminations.count >= 2 {
            webglDisabledForStability = true
        }
        if recentProcessTerminations.count >= 4 {
            onEngineError?(String(localized: "The terminal renderer stopped repeatedly due to memory pressure. Tap Reload to try again."))
            return
        }
        reloadEngine()
    }

    // MARK: - Helpers

    private static func parseCellBox(_ value: Any?) -> TerminalCellBox? {
        guard let dict = value as? [String: Any],
              let w = dict["cellWidth"] as? Double,
              let h = dict["cellHeight"] as? Double,
              w > 0, h > 0 else { return nil }
        let scale = (dict["fontScale"] as? Double) ?? 1.0
        return TerminalCellBox(cellWidth: w, cellHeight: h, fontScale: scale)
    }

    private static func makeBootstrapScript(
        textScale: Double,
        fontChoice: TerminalFontChoice,
        shown: Bool
    ) -> String {
        let styleJSONData = (try? JSONSerialization.data(withJSONObject: fontChoice.fontStylePayload)) ?? Data("{}".utf8)
        let styleJSON = String(data: styleJSONData, encoding: .utf8) ?? "{}"
        return """
        (function() {
          window.__orcaTerminalTextScale = \(textScale);
          window.__orcaTerminalFontStyle = \(styleJSON);
          window.__orcaTerminalShown = \(shown ? "true" : "false");
          window.__orcaTerminalWebgl = true;
          var sink = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(handlerName);
          window.ReactNativeWebView = {
            postMessage: function(msg) {
              if (sink) sink.postMessage(typeof msg === 'string' ? msg : JSON.stringify(msg));
            }
          };
          window.__adeckDeliver = function(json) {
            window.dispatchEvent(new MessageEvent('message', { data: json }));
          };
        })();
        """
    }

    private static func makeLocalizedSelectionScript() -> String {
        let copyLabel = jsonEscaped(String(localized: "Copy"))
        let selectAllLabel = jsonEscaped(String(localized: "Select all"))
        return """
        (function() {
          var copyBtn = document.getElementById('sel-menu-copy');
          if (copyBtn) copyBtn.textContent = \(copyLabel);
          var allBtn = document.getElementById('sel-menu-all');
          if (allBtn) allBtn.textContent = \(selectAllLabel);
        })();
        """
    }

    private static func jsonEscaped(_ string: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [string]),
              let arr = String(data: data, encoding: .utf8),
              arr.count >= 2 else {
            return "\"\""
        }
        return String(arr.dropFirst().dropLast())
    }
}

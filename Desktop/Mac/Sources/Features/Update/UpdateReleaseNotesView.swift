import AppKit
import SwiftUI
import WebKit

/// Builds theme-adaptive, script-free HTML documents for Sparkle release notes
/// rendered inside the Adeck update window.
enum UpdateReleaseNotesHTMLBuilder {
    /// Returns `true` only for safe web links that should open in the user's
    /// default browser instead of navigating inside the release-notes view.
    static func shouldOpenExternally(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    static func render(_ content: UpdateState.ReleaseNotesContent, isDark: Bool) -> String {
        switch content {
        case .html(let rawHTML):
            return wrapHTML(rawHTML, isDark: isDark)
        case .plainText(let plainText):
            return wrapPlainText(plainText, isDark: isDark)
        }
    }

    static func wrapPlainText(_ plainText: String, isDark: Bool) -> String {
        let escaped = escapeHTML(plainText)
        let paragraphs = escaped
            .components(separatedBy: "\n\n")
            .map { paragraph -> String in
                let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
                let withBreaks = trimmed.replacingOccurrences(of: "\n", with: "<br>")
                return "<p>\(withBreaks)</p>"
            }
            .joined(separator: "\n")
        return wrapHTML(paragraphs, isDark: isDark)
    }

    static func wrapHTML(_ rawHTML: String, isDark: Bool) -> String {
        let styleBlock = "<style>\(stylesheet(isDark: isDark))</style>"
        let lower = rawHTML.lowercased()
        if let headCloseRange = lower.range(of: "</head>") {
            let offset = lower.distance(from: lower.startIndex, to: headCloseRange.lowerBound)
            let index = rawHTML.index(rawHTML.startIndex, offsetBy: offset)
            var result = rawHTML
            result.insert(contentsOf: styleBlock, at: index)
            return result
        }
        if let htmlRange = lower.range(of: "<html") {
            let offset = lower.distance(from: lower.startIndex, to: htmlRange.lowerBound)
            let index = rawHTML.index(rawHTML.startIndex, offsetBy: offset)
            var result = rawHTML
            result.insert(contentsOf: styleBlock, at: index)
            return result
        }
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        \(styleBlock)
        </head>
        <body>
        \(rawHTML)
        </body>
        </html>
        """
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func stylesheet(isDark: Bool) -> String {
        let scheme = isDark ? "dark" : "light"
        let fg = isDark ? "rgba(235, 237, 242, 0.86)" : "rgba(24, 28, 36, 0.86)"
        let fgStrong = isDark ? "rgba(255, 255, 255, 0.96)" : "rgba(15, 18, 24, 0.96)"
        let fgMuted = isDark ? "rgba(235, 237, 242, 0.58)" : "rgba(24, 28, 36, 0.58)"
        let codeBg = isDark ? "rgba(255, 255, 255, 0.08)" : "rgba(0, 0, 0, 0.055)"
        let codeBorder = isDark ? "rgba(255, 255, 255, 0.10)" : "rgba(0, 0, 0, 0.09)"
        let border = isDark ? "rgba(255, 255, 255, 0.12)" : "rgba(0, 0, 0, 0.10)"
        let link = isDark ? "#58A6FF" : "#0969DA"

        return """
        :root {
            color-scheme: \(scheme);
            --fg: \(fg);
            --fg-strong: \(fgStrong);
            --fg-muted: \(fgMuted);
            --code-bg: \(codeBg);
            --code-border: \(codeBorder);
            --border: \(border);
            --link: \(link);
        }
        html, body {
            background: transparent !important;
            color: var(--fg) !important;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif !important;
            font-size: 13px !important;
            line-height: 1.62 !important;
            margin: 0 !important;
            padding: 14px 16px !important;
            -webkit-font-smoothing: antialiased;
            word-wrap: break-word;
            overflow-wrap: break-word;
        }
        body > :first-child {
            margin-top: 0 !important;
        }
        body > :last-child {
            margin-bottom: 0 !important;
        }
        h1, h2, h3, h4 {
            color: var(--fg-strong) !important;
            font-weight: 600 !important;
            line-height: 1.35 !important;
            margin: 1.1em 0 0.45em !important;
        }
        h1 { font-size: 15px !important; }
        h2 { font-size: 14px !important; }
        h3, h4 { font-size: 13px !important; }
        p {
            margin: 0.55em 0;
        }
        ul, ol {
            margin: 0.6em 0;
            padding-left: 18px;
        }
        li {
            margin: 0.5em 0;
        }
        strong, b {
            color: var(--fg-strong);
            font-weight: 600;
        }
        code {
            font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, monospace;
            font-size: 12px;
            padding: 1.5px 5.5px;
            border-radius: 5px;
            background: var(--code-bg);
            border: 1px solid var(--code-border);
            color: var(--fg-strong);
        }
        pre {
            margin: 0.75em 0;
            padding: 10px 12px;
            border-radius: 8px;
            background: var(--code-bg);
            border: 1px solid var(--code-border);
            overflow-x: auto;
        }
        pre code {
            background: transparent;
            border: none;
            padding: 0;
            font-size: 11.5px;
        }
        a {
            color: var(--link);
            text-decoration: none;
        }
        a:hover {
            text-decoration: underline;
        }
        hr {
            border: none;
            border-top: 1px solid var(--border);
            margin: 1em 0;
        }
        blockquote {
            margin: 0.7em 0;
            padding: 2px 0 2px 12px;
            border-left: 3px solid var(--border);
            color: var(--fg-muted);
        }
        img, video {
            max-width: 100%;
            height: auto;
            display: block;
            margin: 10px 0;
            border-radius: 9px;
            border: 1px solid var(--border);
        }
        """
    }
}

/// WKWebView subclass whose intrinsic size stays unconstrained so SwiftUI never
/// inflates the update window to the full rendered document height.
private final class ReleaseNotesWKWebView: WKWebView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

/// Renders embedded or Sparkle-downloaded release notes with adaptive Light/Dark
/// styling, script execution disabled, selectable text (`Cmd+C`), and safe
/// external link opening.
struct UpdateReleaseNotesWebView: NSViewRepresentable {
    let content: UpdateState.ReleaseNotesContent
    let colorScheme: ColorScheme

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false

        let webView = ReleaseNotesWKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        webView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        webView.setContentHuggingPriority(.defaultLow, for: .vertical)
        webView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        webView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let html = UpdateReleaseNotesHTMLBuilder.render(content, isDark: colorScheme == .dark)
        guard context.coordinator.lastRenderedHTML != html else { return }
        context.coordinator.lastRenderedHTML = html
        webView.loadHTMLString(html, baseURL: nil)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var lastRenderedHTML: String?

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if navigationAction.navigationType == .linkActivated,
               let url = navigationAction.request.url {
                if UpdateReleaseNotesHTMLBuilder.shouldOpenExternally(url) {
                    NSWorkspace.shared.open(url)
                }
                decisionHandler(.cancel)
                return
            }

            // Allow initial local HTML string load (`about:blank`), block unexpected remote navigations.
            if let url = navigationAction.request.url,
               url.absoluteString != "about:blank",
               navigationAction.targetFrame?.isMainFrame == true {
                if UpdateReleaseNotesHTMLBuilder.shouldOpenExternally(url) {
                    NSWorkspace.shared.open(url)
                }
                decisionHandler(.cancel)
                return
            }

            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url,
               UpdateReleaseNotesHTMLBuilder.shouldOpenExternally(url) {
                NSWorkspace.shared.open(url)
            }
            return nil
        }
    }
}

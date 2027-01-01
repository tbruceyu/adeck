import AppKit
import SwiftUI
import WebKit

/// Shared search state between `WincWorkspaceController`'s scoped key monitor
/// and the floating Find bar.
@MainActor
final class FilePreviewSearchController: ObservableObject {
    let supportsSearch: Bool

    @Published var isPresented = false
    @Published var query = ""
    @Published var options = AgentSessionSearchOptions()
    @Published var findInSelection = false
    @Published var selectionScopeToken = UUID()
    @Published var focusToken = UUID()
    @Published var seedFromSelectionToken: UUID?
    @Published var result = PreviewWebSearchResult.empty
    @Published var activeMatchIndex = 0
    @Published var supportsFindInSelection = true

    /// Tracks whether the Find bar's text field currently holds keyboard focus
    /// (non-published to avoid redundant SwiftUI redraws during focus transitions).
    var isFieldFocused = false

    var onSelectPreviousMatch: (() -> Void)?
    var onSelectNextMatch: (() -> Void)?

    init(supportsSearch: Bool) {
        self.supportsSearch = supportsSearch
    }

    var normalizedQuery: String {
        query
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    var hasQuery: Bool {
        !normalizedQuery.isEmpty
    }

    func open(seedFromSelection: Bool = false) {
        guard supportsSearch else { return }
        if !isPresented {
            isPresented = true
        }
        focusToken = UUID()
        if seedFromSelection {
            seedFromSelectionToken = UUID()
        }
    }

    func close() {
        isPresented = false
        findInSelection = false
        result = .empty
        activeMatchIndex = 0
    }

    func resetForReload() {
        result = .empty
        activeMatchIndex = 0
        if findInSelection {
            findInSelection = false
        }
    }

    func selectPreviousMatch() {
        if let onSelectPreviousMatch {
            onSelectPreviousMatch()
            return
        }
        guard result.count > 0 else { return }
        activeMatchIndex = (activeMatchIndex + result.count - 1) % result.count
    }

    func selectNextMatch() {
        if let onSelectNextMatch {
            onSelectNextMatch()
            return
        }
        guard result.count > 0 else { return }
        activeMatchIndex = (activeMatchIndex + 1) % result.count
    }

    func toggleMatchCase() {
        options.matchCase.toggle()
        activeMatchIndex = 0
    }

    func toggleMatchWholeWord() {
        options.matchWholeWord.toggle()
        activeMatchIndex = 0
    }

    func toggleRegularExpression() {
        options.useRegularExpression.toggle()
        activeMatchIndex = 0
    }

    func toggleFindInSelection() {
        findInSelection.toggle()
        if findInSelection {
            selectionScopeToken = UUID()
        }
        activeMatchIndex = 0
    }

    func applySeededSelection(_ selection: String) {
        guard !selection.isEmpty, selection.count <= 500 else { return }
        let normalized = selection
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.isEmpty else { return }
        query = normalized
        activeMatchIndex = 0
        focusToken = UUID()
    }

    func updateResult(_ next: PreviewWebSearchResult) {
        guard next != result else { return }
        result = next
        if next.count == 0 {
            if activeMatchIndex != 0 {
                activeMatchIndex = 0
            }
        } else if activeMatchIndex != next.activeIndex {
            activeMatchIndex = next.activeIndex
        }
    }
}

// MARK: - Web view (for local HTML rendering)

struct PreviewWebSearchRequest: Equatable {
    var query: String
    var options: AgentSessionSearchOptions
    var activeIndex: Int
    var inSelection: Bool
    var selectionScopeToken: UUID
}

struct PreviewWebSearchResult: Equatable {
    var count: Int
    var activeIndex: Int
    var error: String?

    static let empty = PreviewWebSearchResult(count: 0, activeIndex: 0, error: nil)
}

/// WKWebView's default intrinsic size is the full document. Inside SwiftUI
/// that inflates the hosting view to thousands of points, and scrolling the
/// panel then lays out that giant view on the main thread.
final class PreviewWKWebView: WKWebView {
    var contextFileURL: URL?
    var onToggleSource: (() -> Void)?
    var onOpenWithSystemApp: (() -> Void)?

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        guard let url = contextFileURL else { return }

        menu.addItem(.separator())

        let copyPath = NSMenuItem(
            title: String(localized: "Copy Path"),
            action: #selector(copyContextFilePath(_:)),
            keyEquivalent: ""
        )
        copyPath.target = self
        menu.addItem(copyPath)

        let reveal = NSMenuItem(
            title: String(localized: "Reveal in Finder"),
            action: #selector(revealContextFileInFinder(_:)),
            keyEquivalent: ""
        )
        reveal.target = self
        menu.addItem(reveal)

        let openApp = NSMenuItem(
            title: String(localized: "Open with System App"),
            action: #selector(openContextFileWithSystemApp(_:)),
            keyEquivalent: ""
        )
        openApp.target = self
        menu.addItem(openApp)

        if onToggleSource != nil {
            let toggleSource = NSMenuItem(
                title: String(localized: "View Source"),
                action: #selector(toggleContextSourceMode(_:)),
                keyEquivalent: ""
            )
            toggleSource.target = self
            menu.addItem(toggleSource)
        }

        let reloadItem = NSMenuItem(
            title: String(localized: "Reload from Disk"),
            action: #selector(reloadContextPage(_:)),
            keyEquivalent: ""
        )
        reloadItem.target = self
        menu.addItem(reloadItem)

        _ = url
    }

    @objc private func copyContextFilePath(_ sender: Any?) {
        guard let path = contextFileURL?.path(percentEncoded: false) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    @objc private func revealContextFileInFinder(_ sender: Any?) {
        guard let url = contextFileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func openContextFileWithSystemApp(_ sender: Any?) {
        if let onOpenWithSystemApp {
            onOpenWithSystemApp()
        } else if let url = contextFileURL {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleContextSourceMode(_ sender: Any?) {
        onToggleSource?()
    }

    @objc private func reloadContextPage(_ sender: Any?) {
        reloadFromOrigin()
    }
}

enum PreviewWebNavigationPolicy {
    private static let localHTMLExtensions: Set<String> = ["html", "htm", "xhtml"]

    /// Decides whether an activated link should open in the user's default system
    /// application instead of navigating inside the preview WebView.
    static func shouldOpenExternally(
        destination: URL,
        currentPageURL: URL?,
        readAccessRoot: URL?,
        isRenderedHTMLPage: Bool
    ) -> Bool {
        guard isRenderedHTMLPage else { return true }
        if destination.scheme?.lowercased() == "javascript" {
            return false
        }
        guard destination.isFileURL else { return true }
        let normalizedDestination = destination.standardizedFileURL
        if let current = currentPageURL?.standardizedFileURL,
           normalizedDestination.path == current.path {
            return false
        }
        if localHTMLExtensions.contains(normalizedDestination.pathExtension.lowercased()),
           let root = readAccessRoot?.standardizedFileURL {
            let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
            if normalizedDestination.path.hasPrefix(rootPath) {
                return false
            }
        }
        return true
    }
}

/// A minimal WKWebView wrapper that renders a local HTML page directly in the
/// system WebView.
struct PreviewWebView: NSViewRepresentable {
    let htmlFile: URL
    let readAccessURL: URL
    let isRenderedHTMLPage: Bool
    let searchRequest: PreviewWebSearchRequest?
    let seedFromSelectionToken: UUID?
    let onSeedSelection: (String) -> Void
    let onSearchResult: (PreviewWebSearchResult) -> Void
    var onToggleSource: (() -> Void)? = nil
    var onOpenWithSystemApp: (() -> Void)? = nil

    func makeNSView(context: Context) -> PreviewWKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.searchScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        let webView = PreviewWKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        webView.setContentHuggingPriority(.defaultLow, for: .vertical)
        webView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        webView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        webView.setValue(isRenderedHTMLPage, forKey: "drawsBackground")
        webView.contextFileURL = htmlFile
        webView.onToggleSource = onToggleSource
        webView.onOpenWithSystemApp = onOpenWithSystemApp
        context.coordinator.lastDrawsBackground = isRenderedHTMLPage
        return webView
    }

    func updateNSView(_ webView: PreviewWKWebView, context: Context) {
        context.coordinator.onSearchResult = onSearchResult
        context.coordinator.onSeedSelection = onSeedSelection
        context.coordinator.searchRequest = searchRequest
        context.coordinator.readAccessURL = readAccessURL
        context.coordinator.isRenderedHTMLPage = isRenderedHTMLPage
        webView.contextFileURL = htmlFile
        webView.onToggleSource = onToggleSource
        webView.onOpenWithSystemApp = onOpenWithSystemApp
        if context.coordinator.lastDrawsBackground != isRenderedHTMLPage {
            context.coordinator.lastDrawsBackground = isRenderedHTMLPage
            webView.setValue(isRenderedHTMLPage, forKey: "drawsBackground")
        }
        if context.coordinator.loadedFile != htmlFile {
            context.coordinator.loadedFile = htmlFile
            context.coordinator.isPageLoaded = false
            context.coordinator.appliedSearchRequest = nil
            context.coordinator.handledSeedToken = seedFromSelectionToken
            webView.loadFileURL(htmlFile, allowingReadAccessTo: readAccessURL)
            return
        }
        if let seedFromSelectionToken,
           context.coordinator.handledSeedToken != seedFromSelectionToken {
            context.coordinator.handledSeedToken = seedFromSelectionToken
            context.coordinator.seedSelectionIfAvailable(from: webView)
        }
        context.coordinator.applySearchIfNeeded(to: webView)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var loadedFile: URL?
        var readAccessURL: URL?
        var isRenderedHTMLPage = false
        var lastDrawsBackground = false
        var searchRequest: PreviewWebSearchRequest?
        var appliedSearchRequest: PreviewWebSearchRequest?
        var handledSeedToken: UUID?
        var onSeedSelection: ((String) -> Void)?
        var onSearchResult: ((PreviewWebSearchResult) -> Void)?
        var isPageLoaded = false
        private var searchGeneration = 0

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if navigationAction.navigationType == .linkActivated,
               let url = navigationAction.request.url,
               PreviewWebNavigationPolicy.shouldOpenExternally(
                   destination: url,
                   currentPageURL: webView.url ?? loadedFile,
                   readAccessRoot: readAccessURL,
                   isRenderedHTMLPage: isRenderedHTMLPage
               ) {
                NSWorkspace.shared.open(url)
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
            if navigationAction.targetFrame == nil,
               let url = navigationAction.request.url {
                NSWorkspace.shared.open(url)
            }
            return nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isPageLoaded = true
            appliedSearchRequest = nil
            applySearchIfNeeded(to: webView)
        }

        func seedSelectionIfAvailable(from webView: WKWebView) {
            guard isPageLoaded else { return }
            let script = "window.getSelection ? window.getSelection().toString() : ''"
            webView.evaluateJavaScript(script) { [weak self] raw, _ in
                guard let self, let text = raw as? String, !text.isEmpty else { return }
                self.onSeedSelection?(text)
            }
        }

        func applySearchIfNeeded(to webView: WKWebView) {
            guard isPageLoaded,
                  appliedSearchRequest != searchRequest else { return }
            let previousScopeToken = appliedSearchRequest?.selectionScopeToken
            let previousInSelection = appliedSearchRequest?.inSelection ?? false
            let request = searchRequest ?? PreviewWebSearchRequest(
                query: "",
                options: AgentSessionSearchOptions(),
                activeIndex: 0,
                inSelection: false,
                selectionScopeToken: UUID()
            )
            let captureSelection = request.inSelection
                && (!previousInSelection || previousScopeToken != request.selectionScopeToken)
            appliedSearchRequest = searchRequest
            searchGeneration += 1
            let generation = searchGeneration
            if !request.query.isEmpty {
                do {
                    _ = try AgentSessionSearchPattern(query: request.query, options: request.options)
                } catch {
                    Self.clearSearch(in: webView, clearScope: !request.inSelection)
                    onSearchResult?(PreviewWebSearchResult(
                        count: 0,
                        activeIndex: 0,
                        error: String(localized: "Invalid regular expression")
                    ))
                    return
                }
            }
            guard let payload = Self.payload(for: request, captureSelection: captureSelection) else { return }
            let script = "window.adeckPreviewSearch && window.adeckPreviewSearch(\(payload));"
            webView.evaluateJavaScript(script) { [weak self] rawResult, error in
                guard let self,
                      generation == self.searchGeneration else { return }
                if error != nil {
                    self.onSearchResult?(PreviewWebSearchResult(
                        count: 0,
                        activeIndex: 0,
                        error: String(localized: "Invalid regular expression")
                    ))
                    return
                }
                guard let dictionary = rawResult as? [String: Any] else {
                    self.onSearchResult?(.empty)
                    return
                }
                let errorText = dictionary["error"] is NSNull
                    ? nil
                    : dictionary["error"] as? String
                let count = (dictionary["count"] as? NSNumber)?.intValue
                    ?? dictionary["count"] as? Int
                    ?? 0
                let activeIndex = (dictionary["activeIndex"] as? NSNumber)?.intValue
                    ?? dictionary["activeIndex"] as? Int
                    ?? 0
                self.onSearchResult?(PreviewWebSearchResult(
                    count: count,
                    activeIndex: activeIndex,
                    error: errorText == nil ? nil : String(localized: "Invalid regular expression")
                ))
            }
        }

        private static func payload(for request: PreviewWebSearchRequest, captureSelection: Bool) -> String? {
            let payload: [String: Any] = [
                "query": request.query,
                "matchCase": request.options.matchCase,
                "matchWholeWord": request.options.matchWholeWord,
                "useRegularExpression": request.options.useRegularExpression,
                "activeIndex": request.activeIndex,
                "inSelection": request.inSelection,
                "captureSelection": captureSelection,
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let string = String(data: data, encoding: .utf8) else {
                return nil
            }
            return string
        }

        private static func clearSearch(in webView: WKWebView, clearScope: Bool) {
            let payload = """
            {"query":"","matchCase":false,"matchWholeWord":false,"useRegularExpression":false,"activeIndex":0,"inSelection":\(!clearScope),"captureSelection":false}
            """
            webView.evaluateJavaScript(
                "window.adeckPreviewSearch && window.adeckPreviewSearch(\(payload));",
                completionHandler: nil
            )
        }
    }

    private static let searchScript = #"""
    (function () {
      if (window.adeckPreviewSearch) return;

      var BLOCK_TAGS = new Set([
        'P', 'DIV', 'LI', 'TR', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6',
        'BLOCKQUOTE', 'PRE', 'SECTION', 'ARTICLE', 'HEADER', 'FOOTER'
      ]);

      function unwrapElements(root, selector) {
        Array.from(root.querySelectorAll(selector)).forEach(function (el) {
          var parent = el.parentNode;
          if (!parent) return;
          while (el.firstChild) {
            parent.insertBefore(el.firstChild, el);
          }
          parent.removeChild(el);
          parent.normalize();
        });
      }

      function clearSearchMarks(root) {
        unwrapElements(root, 'mark.adeck-search-match');
        unwrapElements(root, 'span.adeck-search-scope');
      }

      function escapeRegExp(value) {
        return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
      }

      function shouldSkip(node, includeMarks) {
        var el = node.parentElement;
        while (el) {
          var tag = el.tagName;
          if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'TEXTAREA' || tag === 'INPUT') {
            return true;
          }
          if (el.classList) {
            if (el.classList.contains('gutter')) return true;
            if (!includeMarks && el.classList.contains('adeck-search-match')) return true;
          }
          el = el.parentElement;
        }
        return false;
      }

      function nearestBlockAncestor(node) {
        var el = node.parentElement;
        while (el && el !== document.body) {
          if (BLOCK_TAGS.has(el.tagName)) return el;
          el = el.parentElement;
        }
        return document.body;
      }

      function textSegments(root, includeMarks) {
        var walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
          acceptNode: function (node) {
            if (!node.nodeValue || shouldSkip(node, includeMarks)) return NodeFilter.FILTER_REJECT;
            return NodeFilter.FILTER_ACCEPT;
          }
        });
        var segments = [];
        var text = '';
        var prevBlock = null;
        var node;
        while ((node = walker.nextNode())) {
          var value = node.nodeValue || '';
          var block = nearestBlockAncestor(node);
          if (prevBlock && block !== prevBlock && text.length > 0 && !text.endsWith('\n')) {
            text += '\n';
          }
          prevBlock = block;
          segments.push({
            node: node,
            text: value,
            start: text.length,
            end: text.length + value.length,
            scopeChunks: [],
            chunks: []
          });
          text += value;
        }
        return { text: text, segments: segments };
      }

      function captureSelectionOffsets(segments) {
        var sel = window.getSelection ? window.getSelection() : null;
        if (!sel || sel.rangeCount === 0 || sel.isCollapsed) return null;
        var range = sel.getRangeAt(0);
        var startOffset = null;
        var endOffset = null;
        for (var i = 0; i < segments.length; i += 1) {
          var seg = segments[i];
          var nodeRange = document.createRange();
          nodeRange.selectNodeContents(seg.node);
          if (range.compareBoundaryPoints(Range.END_TO_START, nodeRange) >= 0) continue;
          if (range.compareBoundaryPoints(Range.START_TO_END, nodeRange) <= 0) break;
          var localStart = seg.node === range.startContainer ? range.startOffset : 0;
          var localEnd = seg.node === range.endContainer ? range.endOffset : seg.text.length;
          localStart = Math.max(0, Math.min(localStart, seg.text.length));
          localEnd = Math.max(localStart, Math.min(localEnd, seg.text.length));
          if (localStart < localEnd) {
            if (startOffset === null) startOffset = seg.start + localStart;
            endOffset = seg.start + localEnd;
          }
        }
        if (startOffset === null || endOffset === null || startOffset >= endOffset) return null;
        return { start: startOffset, end: endOffset };
      }

      function addRangeToSegments(segments, rangeStart, rangeEnd, key, ordinal) {
        for (var i = 0; i < segments.length; i += 1) {
          var segment = segments[i];
          if (segment.end <= rangeStart) continue;
          if (segment.start >= rangeEnd) break;
          var localStart = Math.max(rangeStart, segment.start) - segment.start;
          var localEnd = Math.min(rangeEnd, segment.end) - segment.start;
          if (localStart < localEnd) {
            segment[key].push({ start: localStart, end: localEnd, ordinal: ordinal });
          }
        }
      }

      function ensureSearchStyles() {
        if (document.getElementById('adeck-preview-search-style')) return;
        var style = document.createElement('style');
        style.id = 'adeck-preview-search-style';
        style.textContent =
          'mark.adeck-search-match{background:rgba(234,179,8,.38);color:inherit;border-radius:2px;}' +
          'mark.adeck-search-match.current{background:rgba(249,115,22,.85);color:#fff;border-radius:2px;}' +
          'span.adeck-search-scope{background:rgba(59,130,246,.14);}';
        (document.head || document.documentElement).appendChild(style);
      }

      function replaceMarkedSegments(segments, active) {
        ensureSearchStyles();
        var currentAssigned = false;
        segments.forEach(function (segment) {
          if (!segment.chunks.length && !segment.scopeChunks.length) return;
          if (!segment.node.parentNode) return;
          var boundaries = new Set([0, segment.text.length]);
          segment.scopeChunks.forEach(function (c) { boundaries.add(c.start); boundaries.add(c.end); });
          segment.chunks.forEach(function (c) { boundaries.add(c.start); boundaries.add(c.end); });
          var points = Array.from(boundaries).sort(function (a, b) { return a - b; });
          var fragment = document.createDocumentFragment();

          for (var i = 0; i < points.length - 1; i += 1) {
            var a = points[i], b = points[i + 1];
            if (a >= b) continue;
            var slice = segment.text.slice(a, b);
            var inScope = segment.scopeChunks.some(function (c) { return c.start <= a && c.end >= b; });
            var matchChunk = segment.chunks.find(function (c) { return c.start <= a && c.end >= b; });

            var node = document.createTextNode(slice);
            if (matchChunk) {
              var mark = document.createElement('mark');
              var isCurrent = matchChunk.ordinal === active;
              mark.className = 'adeck-search-match' + (isCurrent ? ' current' : '');
              if (isCurrent && !currentAssigned) {
                mark.id = 'adeck-current-search-match';
                currentAssigned = true;
              }
              mark.appendChild(node);
              node = mark;
            }
            if (inScope) {
              var scopeSpan = document.createElement('span');
              scopeSpan.className = 'adeck-search-scope';
              scopeSpan.appendChild(node);
              node = scopeSpan;
            }
            fragment.appendChild(node);
          }
          segment.node.parentNode.replaceChild(fragment, segment.node);
        });
      }

      window.adeckPreviewSearch = function (payload) {
        var root = document.body;
        if (payload && payload.inSelection && payload.captureSelection) {
          // Capture DOM selection offsets before unwrapping existing marks so
          // a selection anchored inside a previous match highlight stays intact.
          var preIndexed = textSegments(root, true);
          window.__adeckSelectionScope = captureSelectionOffsets(preIndexed.segments);
        }

        clearSearchMarks(root);

        if (!payload || !payload.inSelection) {
          window.__adeckSelectionScope = null;
        }

        var indexed = textSegments(root, false);

        var scope = (payload && payload.inSelection) ? window.__adeckSelectionScope : null;
        if (scope) {
          addRangeToSegments(indexed.segments, scope.start, scope.end, 'scopeChunks', -1);
        }

        var query = String((payload && payload.query) || '').replace(/\r\n?/g, '\n');
        if (!query) {
          if (scope) replaceMarkedSegments(indexed.segments, -1);
          return { count: 0, activeIndex: 0, error: null };
        }

        if (payload && payload.inSelection && !scope) {
          return { count: 0, activeIndex: 0, error: null };
        }

        var regex;
        try {
          var pattern = payload.useRegularExpression ? query : escapeRegExp(query);
          if (payload.matchWholeWord) {
            pattern = '(?<![\\p{L}\\p{N}_])(?:' + pattern + ')(?![\\p{L}\\p{N}_])';
          }
          regex = new RegExp(pattern, 'g' + (payload.matchCase ? '' : 'i') + 'u');
        } catch (e) {
          if (scope) replaceMarkedSegments(indexed.segments, -1);
          return { count: 0, activeIndex: 0, error: String(e && e.message || e) };
        }

        var searchStart = scope ? scope.start : 0;
        var searchEnd = scope ? scope.end : indexed.text.length;
        var haystack = scope ? indexed.text.slice(searchStart, searchEnd) : indexed.text;

        var count = 0;
        regex.lastIndex = 0;
        var match;
        while ((match = regex.exec(haystack)) !== null) {
          var value = match[0] || '';
          if (value.length === 0) {
            regex.lastIndex += 1;
            continue;
          }
          addRangeToSegments(
            indexed.segments,
            searchStart + match.index,
            searchStart + match.index + value.length,
            'chunks',
            count
          );
          count += 1;
        }

        if (count === 0) {
          if (scope) replaceMarkedSegments(indexed.segments, -1);
          return { count: 0, activeIndex: 0, error: null };
        }
        var active = Math.max(0, Math.min(Number(payload.activeIndex) || 0, count - 1));
        replaceMarkedSegments(indexed.segments, active);

        var current = document.getElementById('adeck-current-search-match');
        if (current) current.scrollIntoView({ block: 'center', inline: 'nearest' });
        return { count: count, activeIndex: active, error: null };
      };
    })();
    """#
}

// MARK: - Title bar (drag + double-click zoom)

/// A transparent AppKit layer placed behind the header. A single drag moves the
/// window; a double-click zooms it to fill the screen (and restores on the next
/// double-click), mirroring a native title bar. The SwiftUI buttons render in
/// front, so only the empty header area triggers this.
struct WindowTitleBarArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { TitleBarView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class TitleBarView: NSView {
        // Receive mouse events ourselves rather than letting the window auto-move,
        // so we can distinguish a drag from a double-click.
        override var mouseDownCanMoveWindow: Bool { false }

        // Double-click zooms/restores. We only start a window drag once the
        // pointer actually moves, so calling performDrag never swallows the
        // second click of a double-click.
        override func mouseDown(with event: NSEvent) {
            if event.clickCount >= 2 {
                window?.zoom(nil)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

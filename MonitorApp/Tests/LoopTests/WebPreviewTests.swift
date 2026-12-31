import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import Loop

final class WebPreviewTests: XCTestCase {

    // MARK: - URL Normalization

    func testURLNormalizerHandlesPortShorthandsLocalNetsAndPublicDomains() {
        // Bare port & leading-colon port shorthands -> loopback HTTP
        XCTAssertEqual(WebURLNormalizer.normalize(":3403")?.absoluteString, "http://localhost:3403")
        XCTAssertEqual(WebURLNormalizer.normalize("3403")?.absoluteString, "http://localhost:3403")
        XCTAssertEqual(
            WebURLNormalizer.normalize(":5173/dashboard?tab=overview")?.absoluteString,
            "http://localhost:5173/dashboard?tab=overview"
        )
        XCTAssertEqual(
            WebURLNormalizer.normalize("3000/api/health")?.absoluteString,
            "http://localhost:3000/api/health"
        )
        XCTAssertNil(WebURLNormalizer.normalize(":0"))
        XCTAssertNil(WebURLNormalizer.normalize("99999"))
        XCTAssertNil(WebURLNormalizer.normalize("   "))
        XCTAssertNil(WebURLNormalizer.normalize("javascript:alert(1)"))

        // Localhost, loopback IP, 0.0.0.0, Tailscale 100.*, LAN 192.168.* / 10.* & .local -> HTTP
        XCTAssertEqual(WebURLNormalizer.normalize("localhost:3000")?.absoluteString, "http://localhost:3000")
        XCTAssertEqual(WebURLNormalizer.normalize("127.0.0.1:8080/app")?.absoluteString, "http://127.0.0.1:8080/app")
        XCTAssertEqual(WebURLNormalizer.normalize("[::1]:8000")?.absoluteString, "http://[::1]:8000")
        XCTAssertEqual(WebURLNormalizer.normalize("0.0.0.0:4173")?.absoluteString, "http://0.0.0.0:4173")
        XCTAssertEqual(WebURLNormalizer.normalize("100.84.12.9:3403")?.absoluteString, "http://100.84.12.9:3403")
        XCTAssertEqual(WebURLNormalizer.normalize("192.168.1.42:5173")?.absoluteString, "http://192.168.1.42:5173")
        XCTAssertEqual(WebURLNormalizer.normalize("10.0.0.15:8080")?.absoluteString, "http://10.0.0.15:8080")
        XCTAssertEqual(WebURLNormalizer.normalize("p620.local:3403")?.absoluteString, "http://p620.local:3403")

        // External public domains -> HTTPS
        XCTAssertEqual(WebURLNormalizer.normalize("linear.app")?.absoluteString, "https://linear.app")
        XCTAssertEqual(WebURLNormalizer.normalize("docs.rs/tokio")?.absoluteString, "https://docs.rs/tokio")

        // Explicit schemes (including file://) preserved verbatim
        XCTAssertEqual(WebURLNormalizer.normalize("http://linear.app")?.absoluteString, "http://linear.app")
        XCTAssertEqual(
            WebURLNormalizer.normalize("https://localhost:8443/secure")?.absoluteString,
            "https://localhost:8443/secure"
        )
        let fileURL = WebURLNormalizer.normalize("file:///tmp/preview.html")
        XCTAssertEqual(fileURL?.isFileURL, true)
        XCTAssertEqual(fileURL?.path, "/tmp/preview.html")
    }

    // MARK: - Pin Reindexing & Console Error Ring Buffer

    @MainActor
    func testPinnedElementRemovalReindexesSequentiallyAndStoreSyncs() {
        let store = WebPreviewStore()
        let tabID = store.activeTabID

        let firstID = UUID()
        let secondID = UUID()
        let thirdID = UUID()

        let initial = [
            PinnedDOMElement(
                id: firstID,
                index: 1,
                tabID: tabID,
                pageURL: "http://localhost:3403",
                selector: "#header-cta",
                tagName: "button",
                elementID: "header-cta",
                comment: "改成主色胶囊按钮"
            ),
            PinnedDOMElement(
                id: secondID,
                index: 2,
                tabID: tabID,
                pageURL: "http://localhost:3403",
                selector: ".status-pill",
                tagName: "span",
                classList: ["status-pill"],
                comment: "字号缩小到 11px"
            ),
            PinnedDOMElement(
                id: thirdID,
                index: 3,
                tabID: tabID,
                pageURL: "http://localhost:3403",
                selector: "footer > a:nth-of-type(2)",
                tagName: "a",
                comment: "去掉下划线"
            ),
        ]

        store.restorePins(initial, for: tabID)
        XCTAssertEqual(store.activePins.map(\.index), [1, 2, 3])
        XCTAssertTrue(store.hasActiveComposableContext)

        store.removePin(id: secondID)
        XCTAssertEqual(store.activePins.count, 2)
        XCTAssertEqual(store.activePins.map(\.id), [firstID, thirdID])
        XCTAssertEqual(store.activePins.map(\.index), [1, 2])
        XCTAssertEqual(store.activePins.map(\.badgeLabel), ["#1", "#2"])

        store.clearActivePins()
        XCTAssertTrue(store.activePins.isEmpty)
        XCTAssertFalse(store.hasActiveComposableContext)
    }

    func testBrowserTabConsoleErrorRingBufferCapsAtTwentyEntries() {
        var tab = WebBrowserTab()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        for idx in 1...25 {
            tab.appendConsoleError(
                WebConsoleEntry(
                    level: "error",
                    message: "Error #\(idx)",
                    source: "App.tsx:\(idx)",
                    timestamp: baseDate.addingTimeInterval(Double(idx))
                )
            )
        }

        XCTAssertEqual(tab.consoleErrors.count, WebBrowserTab.maxConsoleErrors)
        XCTAssertEqual(tab.consoleErrors.first?.message, "Error #6")
        XCTAssertEqual(tab.consoleErrors.last?.message, "Error #25")
    }

    // MARK: - Prompt Formatting

    func testPromptFormatterBuildsStructuredAnnotationsAndFiltersDefaultStyles() throws {
        let tabID = UUID()
        let longInner = String(repeating: "x", count: 420)
        let pin = PinnedDOMElement(
            index: 1,
            tabID: tabID,
            pageURL: "http://localhost:3403/settings",
            selector: "#reconnect-btn",
            tagName: "BUTTON",
            elementID: "reconnect-btn",
            classList: ["btn", "reconnect"],
            role: "button",
            textSnippet: "重新连接节点",
            htmlSnippet: "<button id=\"reconnect-btn\" class=\"btn reconnect\">\(longInner)</button>",
            sourceLocation: "src/views/OfflineView.tsx:42",
            boundingRect: WebElementRect(x: 120.2, y: 47.8, width: 142.0, height: 36.0),
            computedStyles: [
                "display": "inline-flex",
                "position": "static",
                "alignItems": "center",
                "gap": "8px",
                "padding": "6px 14px",
                "margin": "0px",
                "backgroundColor": "rgba(0, 0, 0, 0)",
                "borderRadius": "999px",
                "opacity": "1",
            ],
            comment: "主按钮圆角与高度对齐工具栏 28px"
        )
        let consoleEntry = WebConsoleEntry(
            level: "error",
            message: "TypeError: Cannot read properties of undefined (reading 'host')",
            source: "OfflineView.tsx:58"
        )

        let block = try XCTUnwrap(
            WebPreviewPromptFormatter.formatContextBlock(
                pageURL: "http://localhost:3403/settings",
                viewportPreset: .mobile,
                pins: [pin],
                consoleErrors: [consoleEntry]
            )
        )

        XCTAssertTrue(block.contains("[Web UI Element Annotations]"))
        XCTAssertTrue(block.contains("Page Address: http://localhost:3403/settings (Viewport: Mobile (390pt))"))
        XCTAssertTrue(block.contains("#1 <button#reconnect-btn.btn.reconnect>"))
        XCTAssertTrue(block.contains("- Comment: 主按钮圆角与高度对齐工具栏 28px"))
        XCTAssertTrue(block.contains("- Source: src/views/OfflineView.tsx:42"))
        XCTAssertTrue(block.contains("- Selector: #reconnect-btn"))
        XCTAssertTrue(block.contains("- Rect: x=120, y=48, w=142, h=36"))
        XCTAssertTrue(block.contains("display: inline-flex"))
        XCTAssertTrue(block.contains("gap: 8px"))
        XCTAssertTrue(block.contains("border-radius: 999px"))
        XCTAssertFalse(block.contains("position: static"))
        XCTAssertFalse(block.contains("margin: 0px"))
        XCTAssertFalse(block.contains("opacity: 1"))
        XCTAssertTrue(block.contains("Console Errors (1):"))
        XCTAssertTrue(block.contains("OfflineView.tsx:58"))

        // HTML line must enforce the 360-char snippet cap
        let htmlLine = try XCTUnwrap(block.components(separatedBy: "\n").first { $0.hasPrefix("- HTML: ") })
        let htmlValue = String(htmlLine.dropFirst("- HTML: ".count))
        XCTAssertLessThanOrEqual(htmlValue.count, WebPreviewPromptFormatter.maxHTMLSnippetLength)

        // Empty user text still composes a complete actionable prompt from inline pin comments
        let composedEmptyDraft = WebPreviewPromptFormatter.composePrompt(
            userText: "   ",
            pageURL: "http://localhost:3403/settings",
            viewportPreset: .responsive,
            pins: [pin],
            hasAnnotatedSnapshot: true
        )
        XCTAssertTrue(composedEmptyDraft.contains("框选编号视口截图"))
        XCTAssertTrue(composedEmptyDraft.contains("[Web UI Element Annotations]"))
    }

    // MARK: - Workspace Split Routing

    @MainActor
    func testWorkspaceStoreToggleWebPreviewManagesRightSplitCleanly() {
        let suiteName = "loop.tests.webpreview.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let monitor = MonitorStore()
        let workspace = WorkspaceStore(defaults: defaults)

        XCTAssertFalse(workspace.activeTabHasSplit)
        XCTAssertFalse(workspace.isRightPaneWebPreview)
        XCTAssertFalse(workspace.activeTabHasWebPreview)
        XCTAssertEqual(workspace.activeTab.left.target, .newChat)

        // First toggle opens `.webPreview` in the right split
        workspace.toggleWebPreview()
        XCTAssertTrue(workspace.activeTabHasSplit)
        XCTAssertTrue(workspace.isRightPaneWebPreview)
        XCTAssertTrue(workspace.activeTabHasWebPreview)
        XCTAssertEqual(workspace.activeTab.right?.target, .webPreview)
        XCTAssertEqual(workspace.activeTab.left.target, .newChat)
        XCTAssertEqual(workspace.threadTitle(for: .webPreview, store: monitor), "Preview")
        XCTAssertEqual(workspace.tabTitle(workspace.activeTab, store: monitor), "Start a Loop · Preview")

        // Opening a non-preview target in `.currentPane` preserves the right-side web preview
        workspace.openMemory(placement: .currentPane)
        XCTAssertEqual(workspace.activeTab.left.target, .memory)
        XCTAssertEqual(workspace.activeTab.right?.target, .webPreview)
        XCTAssertEqual(workspace.activeTab.focusedSide, .left)

        // Second toggle closes the right-side web preview while keeping the left pane intact
        workspace.toggleWebPreview()
        XCTAssertFalse(workspace.activeTabHasSplit)
        XCTAssertFalse(workspace.isRightPaneWebPreview)
        XCTAssertFalse(workspace.activeTabHasWebPreview)
        XCTAssertNil(workspace.activeTab.right)
        XCTAssertEqual(workspace.activeTab.left.target, .memory)
        XCTAssertEqual(workspace.activeTab.focusedSide, .left)
    }

    // MARK: - Partial Consumption, Timeout Gate & Non-Destructive Rollback

    @MainActor
    func testConsumeSubmittedContextPartiallyRemovesPinsReindexesInFlightPinsAndPreservesInFlightConsoleErrors() {
        let store = WebPreviewStore()
        let tabID = store.activeTabID
        store.handleURLUpdate(tabID: tabID, url: URL(string: "http://localhost:3403/dashboard")!)
        store.setInspectMode(true)
        XCTAssertTrue(store.isInspectMode)

        let pin1 = PinnedDOMElement(
            index: 1,
            tabID: tabID,
            pageURL: "http://localhost:3403/dashboard",
            selector: "#nav-brand",
            tagName: "a",
            comment: "收敛顶部字重"
        )
        let pin2 = PinnedDOMElement(
            index: 2,
            tabID: tabID,
            pageURL: "http://localhost:3403/dashboard",
            selector: ".hero-cta",
            tagName: "button",
            comment: "高度改为 28px"
        )
        store.restorePins([pin1, pin2], for: tabID)

        let baseTime = Date(timeIntervalSince1970: 1_700_000_100)
        let err1 = WebConsoleEntry(
            level: "error",
            message: "Uncaught ReferenceError: chartConfig is not defined",
            source: "Dashboard.tsx:31",
            timestamp: baseTime
        )
        let err2 = WebConsoleEntry(
            level: "unhandledrejection",
            message: "Unhandled Rejection: HTTP 502",
            source: "api.ts:88",
            timestamp: baseTime.addingTimeInterval(1)
        )
        store.recordConsoleError(err1, for: tabID)
        store.recordConsoleError(err2, for: tabID)
        store.attachConsoleErrors = true

        // Snapshot IDs captured at submission start
        let consumedPinIDs: Set<UUID> = [pin1.id, pin2.id]
        let consumedConsoleErrorIDs: Set<UUID> = [err1.id, err2.id]

        // Simulate in-flight user additions and newly emitted console error while submission awaits
        let inFlightPinA = PinnedDOMElement(
            index: 3,
            tabID: tabID,
            pageURL: "http://localhost:3403/dashboard",
            selector: "#metric-card-1",
            tagName: "div",
            comment: "补齐 1px 描边"
        )
        let inFlightPinB = PinnedDOMElement(
            index: 4,
            tabID: tabID,
            pageURL: "http://localhost:3403/dashboard",
            selector: "footer > span.version",
            tagName: "span",
            comment: "改用等宽数字"
        )
        store.restorePins([pin1, pin2, inFlightPinA, inFlightPinB], for: tabID)

        let inFlightErr = WebConsoleEntry(
            level: "error",
            message: "Warning: ResizeObserver loop completed with undelivered notifications",
            source: "ChartPane.tsx:14",
            timestamp: baseTime.addingTimeInterval(2)
        )
        store.recordConsoleError(inFlightErr, for: tabID)

        // Partial consumption upon submission completion: only captured IDs are cleared
        store.consumeSubmittedContext(
            for: tabID,
            consumedPinIDs: consumedPinIDs,
            consumedConsoleErrorIDs: consumedConsoleErrorIDs
        )

        XCTAssertEqual(store.activePins.map(\.id), [inFlightPinA.id, inFlightPinB.id])
        XCTAssertEqual(store.activePins.map(\.index), [1, 2])
        XCTAssertEqual(store.activePins.map(\.badgeLabel), ["#1", "#2"])
        XCTAssertTrue(store.isInspectMode, "Inspect mode must stay active while unconsumed in-flight pins remain")

        XCTAssertEqual(store.activeConsoleErrors.map(\.id), [inFlightErr.id])
        XCTAssertTrue(store.attachConsoleErrors)
        XCTAssertTrue(store.shouldAttachActiveConsoleErrors)
        XCTAssertTrue(store.hasActiveComposableContext)

        // Consuming the remaining in-flight pins & console error exits inspect mode and resets console toggle
        store.consumeSubmittedContext(
            for: tabID,
            consumedPinIDs: [inFlightPinA.id, inFlightPinB.id],
            consumedConsoleErrorIDs: [inFlightErr.id]
        )

        XCTAssertTrue(store.activePins.isEmpty)
        XCTAssertFalse(store.isInspectMode)
        XCTAssertTrue(store.activeConsoleErrors.isEmpty)
        XCTAssertFalse(store.attachConsoleErrors)
        XCTAssertFalse(store.hasActiveComposableContext)
    }

    func testOneShotContinuationGateEnforcesBoundedTimeoutAndSingleResume() async {
        let gate = OneShotContinuationGate<String>()
        let started = Date()
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            guard gate.install(continuation, timeoutNanoseconds: 60_000_000) else {
                continuation.resume(returning: nil)
                return
            }
            // Deliberately never invoke gate.resolve here to simulate a hung WebContent callback.
        }
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertNil(result)
        XCTAssertTrue(gate.isResolved)
        XCTAssertLessThan(elapsed, 1.0)
        // A late WebKit callback arriving after timeout must be a safe no-op (returns false, never double-resumes).
        XCTAssertFalse(gate.resolve("late-value"))
    }

    @MainActor
    func testFailedSubmissionDraftMergeAndBindingGuardDoNotClobberConcurrentEdits() {
        // Text merge: restores verbatim when empty, prepends with newline when user typed in-flight
        XCTAssertEqual(
            TaskComposerCard.mergeFailedDraftText(draftText: "修复顶部间距", currentText: ""),
            "修复顶部间距"
        )
        XCTAssertEqual(
            TaskComposerCard.mergeFailedDraftText(draftText: "修复顶部间距", currentText: "顺带对齐底部按钮"),
            "修复顶部间距\n顺带对齐底部按钮"
        )
        XCTAssertEqual(
            TaskComposerCard.mergeFailedDraftText(draftText: "", currentText: "在途新输入"),
            "在途新输入"
        )

        // Attachment merge: deduplicates by `id` while keeping both draft and in-flight attachments
        let att1 = ComposerAttachment(url: URL(fileURLWithPath: "/tmp/a.png"))
        let att2 = ComposerAttachment(url: URL(fileURLWithPath: "/tmp/b.png"))
        let att3 = ComposerAttachment(url: URL(fileURLWithPath: "/tmp/c.png"))
        let merged = TaskComposerCard.mergeFailedDraftAttachments(
            draftAttachments: [att1, att2],
            currentAttachments: [att2, att3]
        )
        XCTAssertEqual(merged.map(\.id), [att1.id, att2.id, att3.id])

        // Binding guard: cross-composer binding updates during await are never clobbered
        let suiteName = "loop.tests.webpreview.dispatch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dispatch = DispatchStore(defaults: defaults)
        let firstBinding = NewTaskSubmissionBinding(
            capsuleID: "loop-dev",
            workspace: "/Users/tinzleung/github/loop",
            readOnly: false
        )
        let secondBinding = NewTaskSubmissionBinding(
            capsuleID: "strategy-dev",
            workspace: "/Users/tinzleung/github/orion",
            readOnly: true
        )

        dispatch.restoreNewTaskSubmissionBinding(secondBinding)
        // First composer finishes after second composer changed global binding -> must NOT reset or overwrite secondBinding
        dispatch.resetNewTaskSubmissionBinding(matching: firstBinding)
        XCTAssertEqual(dispatch.currentNewTaskSubmissionBinding(), secondBinding)

        dispatch.restoreNewTaskSubmissionBindingIfUnchangedOrDefault(firstBinding)
        XCTAssertEqual(dispatch.currentNewTaskSubmissionBinding(), secondBinding)

        // Matching binding resets cleanly back to default auto
        dispatch.resetNewTaskSubmissionBinding(matching: secondBinding)
        XCTAssertEqual(dispatch.currentNewTaskSubmissionBinding(), .defaultAuto)
    }

    @MainActor
    func testSwappedLeftWebPreviewTogglesRoutesAndNeverDuplicates() {
        let suiteName = "loop.tests.webpreview.swap.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let workspace = WorkspaceStore(defaults: defaults)
        workspace.toggleWebPreview()
        XCTAssertEqual(workspace.activeTab.left.target, .newChat)
        XCTAssertEqual(workspace.activeTab.right?.target, .webPreview)

        // Swap `.webPreview` to the left pane
        workspace.swapPanes()
        XCTAssertEqual(workspace.activeTab.left.target, .webPreview)
        XCTAssertEqual(workspace.activeTab.right?.target, .newChat)
        XCTAssertTrue(workspace.activeTabHasWebPreview)
        XCTAssertEqual(workspace.activeTab.focusedSide, .left)

        // Navigating to a non-preview target while left `.webPreview` is focused routes to the right pane
        workspace.openMemory(placement: .currentPane)
        XCTAssertEqual(workspace.activeTab.left.target, .webPreview)
        XCTAssertEqual(workspace.activeTab.right?.target, .memory)
        XCTAssertEqual(workspace.activeTab.focusedSide, .right)

        // Calling openWebPreview in either placement focuses existing left preview instead of duplicating
        workspace.openWebPreview(placement: .rightSplit)
        XCTAssertEqual(workspace.activeTab.left.target, .webPreview)
        XCTAssertEqual(workspace.activeTab.right?.target, .memory)
        XCTAssertEqual(workspace.activeTab.focusedSide, .left)

        // Toggling web preview off while `.webPreview` sits on the left promotes the right pane cleanly
        workspace.toggleWebPreview()
        XCTAssertFalse(workspace.activeTabHasSplit)
        XCTAssertFalse(workspace.activeTabHasWebPreview)
        XCTAssertEqual(workspace.activeTab.left.target, .memory)

        // Even if `.webPreview` was left as the sole pane, toggling off resets cleanly to `.newChat`
        workspace.toggleWebPreview()
        workspace.swapPanes()
        workspace.closeSplit(side: .right)
        XCTAssertFalse(workspace.activeTabHasSplit)
        XCTAssertEqual(workspace.activeTab.left.target, .webPreview)
        workspace.toggleWebPreview()
        XCTAssertFalse(workspace.activeTabHasWebPreview)
        XCTAssertEqual(workspace.activeTab.left.target, .newChat)
    }

    @MainActor
    func testLiveWorkspaceCanvasSwapPanesAndTabSwitchKeepWKWebViewMountedInWindow() throws {
        _ = NSApplication.shared
        let suiteName = "loop.tests.webpreview.host.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let htmlURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-web-preview-swap-\(UUID().uuidString).html")
        try "<!doctype html><html><body style='background:#111;color:#fff'>Swap OK</body></html>"
            .write(to: htmlURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: htmlURL) }

        let monitor = MonitorStore()
        let workspace = WorkspaceStore(defaults: defaults)
        let dispatch = DispatchStore(defaults: defaults)
        let supervisor = SupervisorStore()
        let webPreview = WebPreviewStore()

        workspace.toggleWebPreview()
        webPreview.navigate(to: htmlURL.absoluteString)
        let browserTabID = webPreview.activeTabID
        let webView = webPreview.webView(for: browserTabID)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let root = WorkspaceCanvasView(store: monitor, workspace: workspace)
            .environmentObject(dispatch)
            .environmentObject(supervisor)
            .environmentObject(webPreview)
        let hosting = NSHostingView(rootView: root)
        window.contentView = hosting
        window.orderFront(nil)

        func pumpLayout() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
            hosting.layoutSubtreeIfNeeded()
        }

        pumpLayout()
        XCTAssertTrue(webView.window === window, "Initial right split must mount WKWebView in window")
        XCTAssertFalse(webView.isHiddenOrHasHiddenAncestor)
        XCTAssertGreaterThan(webView.frame.width, 300)
        XCTAssertGreaterThan(webView.frame.height, 300)

        // Repeatedly swap panes (Right -> Left -> Right -> Left -> Right)
        for step in 1...4 {
            workspace.swapPanes()
            pumpLayout()
            XCTAssertTrue(webView.window === window, "Swap #\(step) must never detach WKWebView from window")
            XCTAssertNotNil(webView.superview, "Swap #\(step) must preserve live superview")
            XCTAssertFalse(webView.isHiddenOrHasHiddenAncestor)
            XCTAssertGreaterThan(webView.frame.width, 300, "Swap #\(step) must maintain non-zero width")
            XCTAssertGreaterThan(webView.frame.height, 300, "Swap #\(step) must maintain non-zero height")
        }

        // Viewport preset switches must keep the exact same mounted WKWebView live in window
        webPreview.setViewportPreset(.mobile)
        pumpLayout()
        XCTAssertTrue(webView.window === window)
        XCTAssertEqual(webView.frame.width, 390, accuracy: 1.0)

        webPreview.setViewportPreset(.responsive)
        pumpLayout()
        XCTAssertTrue(webView.window === window)
        XCTAssertGreaterThan(webView.frame.width, 500)

        // Opening a second workspace tab with web preview allocates its own independent WKWebView,
        // and switching back to the first workspace tab restores the original WKWebView cleanly.
        let firstWorkspaceTabID = workspace.activeTabID
        let secondPaneID = workspace.openDesignPreviewTab()
        webPreview.activateTab(id: secondPaneID)
        webPreview.navigate(to: htmlURL.absoluteString, in: secondPaneID)
        let secondWebView = webPreview.webView(for: secondPaneID)
        XCTAssertFalse(secondWebView === webView, "Each Design Preview workspace tab must isolate its own WKWebView")
        pumpLayout()
        XCTAssertTrue(secondWebView.window === window, "Second Design Preview tab must mount its own WKWebView cleanly")

        workspace.selectTab(firstWorkspaceTabID)
        pumpLayout()
        XCTAssertTrue(webView.window === window, "Returning to first workspace tab must re-claim its WKWebView cleanly")
    }

    func testSplitHandleClampedFractionMonotonicWithoutLocalOffsetOscillation() {
        let f1 = SplitHandleView.clampedFraction(start: 0.5, translationX: 100, totalWidth: 1000)
        let f2 = SplitHandleView.clampedFraction(start: 0.5, translationX: 120, totalWidth: 1000)
        let f3 = SplitHandleView.clampedFraction(start: 0.5, translationX: -150, totalWidth: 1000)
        XCTAssertEqual(f1, 0.60, accuracy: 0.0001)
        XCTAssertEqual(f2, 0.62, accuracy: 0.0001)
        XCTAssertGreaterThan(f2, f1)
        XCTAssertEqual(f3, 0.35, accuracy: 0.0001)
        XCTAssertEqual(
            SplitHandleView.clampedFraction(start: 0.5, translationX: -900, totalWidth: 1000),
            DS.Metric.splitFractionMin,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            SplitHandleView.clampedFraction(start: 0.5, translationX: 900, totalWidth: 1000),
            DS.Metric.splitFractionMax,
            accuracy: 0.0001
        )
    }

    @MainActor
    func testOpenDesignPreviewTabSinglePaneModeAndBottomComposerProtection() throws {
        let suiteName = "LoopTests.DesignPreviewMode.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let htmlURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-design-preview-\(UUID().uuidString).html")
        try "<!doctype html><html><head><title>Terminal Design</title></head><body><h1>UI</h1></body></html>"
            .write(to: htmlURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: htmlURL) }

        let monitor = MonitorStore()
        let workspace = WorkspaceStore(defaults: defaults)
        let dispatch = DispatchStore(defaults: defaults)
        let supervisor = SupervisorStore()
        let webPreview = WebPreviewStore()

        XCTAssertEqual(workspace.tabs.count, 1)
        XCTAssertFalse(workspace.isActiveTabDesignPreview)

        // 1. Clicking Globe opens a new single-pane Design Preview tab
        let previewPaneID = workspace.openDesignPreviewTab()
        webPreview.activateTab(id: previewPaneID)
        XCTAssertEqual(workspace.tabs.count, 2)
        XCTAssertTrue(workspace.isActiveTabDesignPreview)
        XCTAssertFalse(workspace.activeTabHasSplit)
        XCTAssertEqual(workspace.activeTab.left.id, previewPaneID)
        XCTAssertEqual(workspace.tabTitle(workspace.activeTab, store: monitor), "Preview")

        // 2. Navigating updates the top Chrome tab title to host/title and preserves tab when MonitorStore selection changes
        webPreview.navigate(to: ":3403", in: previewPaneID)
        XCTAssertEqual(workspace.tabTitle(workspace.activeTab, store: monitor), "localhost:3403")
        webPreview.navigate(to: htmlURL.absoluteString, in: previewPaneID)

        let previewTabID = workspace.activeTabID
        monitor.beginSelection("tsk_ui_design_round_1")
        workspace.followSelection(store: monitor)
        XCTAssertEqual(workspace.activeTabID, previewTabID, "Submitting a task from bottom composer must not navigate away from Design Preview tab")
        XCTAssertTrue(workspace.isActiveTabDesignPreview)

        // 3. Binding a task to the preview pane tracks follow-up continuity and supports splitting conversation on left
        webPreview.bindTask("tsk_ui_design_round_1", to: previewPaneID)
        XCTAssertEqual(webPreview.boundTaskRef(for: previewPaneID), "tsk_ui_design_round_1")

        // 4. Mount single-pane Design Preview in NSWindow to verify WKWebView + bottom PaneComposerView layout without sub-tab strip or center URL box
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let root = WorkspaceCanvasView(store: monitor, workspace: workspace)
            .environmentObject(dispatch)
            .environmentObject(supervisor)
            .environmentObject(webPreview)
        let hosting = NSHostingView(rootView: root)
        window.contentView = hosting
        window.orderFront(nil)

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()

        let webView = webPreview.webView(for: previewPaneID)
        XCTAssertTrue(webView.window === window)
        XCTAssertGreaterThan(webView.frame.width, 900, "Single-pane Design Preview must span full canvas width")
        // Toolbar (36pt) + bottom PaneComposerView (~52pt) reduce webView height below full 800pt window height
        XCTAssertLessThan(webView.frame.height, 740, "Bottom task composer must dock cleanly beneath the single-pane preview canvas")
        XCTAssertGreaterThan(webView.frame.height, 550)

        // 5. Splitting Design Preview with conversation moves live WKWebView to right pane without losing window attachment
        workspace.splitDesignPreviewWithConversation(taskRef: "tsk_ui_design_round_1")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(workspace.activeTabHasSplit)
        XCTAssertEqual(workspace.activeTab.left.target, .thread(taskRef: "tsk_ui_design_round_1", executionRef: nil))
        XCTAssertEqual(workspace.activeTab.right?.id, previewPaneID)
        XCTAssertTrue(webView.window === window)

        // 6. Reconciling after closing tab tears down stale controller cleanly
        workspace.closeTab(previewTabID)
        webPreview.reconcileOpenPaneTabs(keeping: workspace.openWebPreviewPaneIDs)
        XCTAssertNil(webPreview.boundTaskRef(for: previewPaneID))
    }

    @MainActor
    func testUnifiedGlassToolbarAndSidebarAlignedTargetPillClamping() throws {
        // 1. Top toolbar height matches ManagedJobsPanelView master bar (32pt)
        XCTAssertEqual(WebPreviewView.toolbarBarHeight, ManagedJobsPanelView<EmptyView>.barHeight)
        XCTAssertEqual(WebPreviewView.toolbarBarHeight, 32)

        // 2. Target conversation pill clamps long Chinese task titles to <= 96pt text width (<= 136pt total pill)
        // while keeping short host/title labels compact without unnecessary padding
        let shortWidth = WebPreviewView.clampedTargetLabelWidth(for: "p620")
        let longTitle = "请根据以下网页元素指向批注（已附带框选编号视口截图）修改对应前端代码并对齐玻璃工具栏"
        let clampedLongWidth = WebPreviewView.clampedTargetLabelWidth(for: longTitle)
        XCTAssertLessThan(shortWidth, 50)
        XCTAssertEqual(clampedLongWidth, WebPreviewView.maxTargetLabelTextWidth)
        XCTAssertLessThanOrEqual(WebPreviewView.maxTargetPillTotalWidth, 136)

        // 3. Pin-only prompt formatting leads with real inline pin comment and TaskTitleFormatter distills legacy prompts
        let tabID = UUID()
        let pin = PinnedDOMElement(
            index: 1,
            tabID: tabID,
            pageURL: "localhost:3003/terminal",
            selector: ".signal-header",
            tagName: "div",
            comment: "收敛顶部工具条圆角与图标间距"
        )
        let composed = WebPreviewPromptFormatter.composePrompt(
            userText: "",
            pageURL: "localhost:3003/terminal",
            viewportPreset: .responsive,
            pins: [pin],
            hasAnnotatedSnapshot: true
        )
        XCTAssertTrue(composed.hasPrefix("收敛顶部工具条圆角与图标间距\n\n"))
        XCTAssertEqual(TaskTitleFormatter.distill(composed), "收敛顶部工具条圆角与图标间距")

        let legacyBoilerplate = """
        请根据以下网页元素指向批注（已附带框选编号视口截图）修改对应前端代码：

        [Web UI Element Annotations]
        Page Address: localhost:3003/terminal (Viewport: Desktop (Responsive))

        #1 <button.create-signal>
        - Comment: 主按钮改为紧凑胶囊样式
        - Selector: button.create-signal
        """
        XCTAssertEqual(TaskTitleFormatter.distill(legacyBoilerplate), "主按钮改为紧凑胶囊样式")
    }

    // MARK: - Search Address Bar, Top-5 Browsing History, Entry Context & Live Agent Preview Control

    func testNormalizeOrSearchPreservesLocalDevTargetsAndRoutesQueriesToSearch() throws {
        XCTAssertEqual(WebPreviewView.addressBarPlaceholder, "Search or enter website name")

        // Direct dev ports, localhost, intranet host:port, and dotted domains open directly
        XCTAssertEqual(WebURLNormalizer.normalizeOrSearch(":3003/terminal")?.host, "localhost")
        XCTAssertEqual(WebURLNormalizer.normalizeOrSearch(":3003/terminal")?.port, 3003)
        XCTAssertEqual(WebURLNormalizer.normalizeOrSearch("3403")?.port, 3403)
        XCTAssertEqual(WebURLNormalizer.normalizeOrSearch("localhost:3003")?.port, 3003)
        XCTAssertEqual(WebURLNormalizer.normalizeOrSearch("p620:3403")?.host, "p620")
        XCTAssertEqual(WebURLNormalizer.normalizeOrSearch("p620:3403")?.scheme, "http")
        XCTAssertEqual(WebURLNormalizer.normalizeOrSearch("linear.app")?.host, "linear.app")
        XCTAssertEqual(WebURLNormalizer.normalizeOrSearch("linear.app")?.scheme, "https")

        // Invalid bare port & script schemes stay rejected
        XCTAssertNil(WebURLNormalizer.normalizeOrSearch(":99999"))
        XCTAssertNil(WebURLNormalizer.normalizeOrSearch("javascript:alert(1)"))

        // Multi-word queries, CJK text, and bare non-localhost keywords route to Google Search
        for query in ["Terminal dev", "网页预览 元素指向", "swiftui"] {
            let url = try XCTUnwrap(WebURLNormalizer.normalizeOrSearch(query))
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "www.google.com")
            XCTAssertEqual(url.path, "/search")
            let comp = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(comp.queryItems?.first(where: { $0.name == "q" })?.value, query)
        }
    }

    @MainActor
    func testPersistentVisitHistoryDeduplicatesCapsAtFiftyAndExposesRecentFive() throws {
        let suiteName = "loop.tests.webpreview.history.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = WebPreviewStore(defaults: defaults)
        XCTAssertTrue(store.visitHistory.isEmpty)
        XCTAssertTrue(store.recentFiveHistory.isEmpty)

        let base = Date(timeIntervalSince1970: 1_700_100_000)
        for idx in 1...55 {
            let port = 3000 + idx
            let url = try XCTUnwrap(WebURLNormalizer.normalize(":\(port)"))
            store.recordHistoryVisit(
                url: url,
                title: "Service \(idx)",
                visitedAt: base.addingTimeInterval(Double(idx)),
                bumpCount: true
            )
        }

        XCTAssertEqual(store.visitHistory.count, WebVisitHistoryItem.maxStoredItems)
        XCTAssertEqual(store.recentFiveHistory.count, 5)
        XCTAssertEqual(
            store.recentFiveHistory.map(\.displayTitle),
            ["Service 55", "Service 54", "Service 53", "Service 52", "Service 51"]
        )

        // Re-visiting Service 52 bumps it to #1 and increments visitCount without duplicating
        let revisitURL = try XCTUnwrap(WebURLNormalizer.normalize(":3052"))
        store.recordHistoryVisit(
            url: revisitURL,
            title: "Terminal Dev Console",
            visitedAt: base.addingTimeInterval(999),
            bumpCount: true
        )
        XCTAssertEqual(store.visitHistory.count, 50)
        XCTAssertEqual(store.recentFiveHistory.first?.displayTitle, "Terminal Dev Console")
        XCTAssertEqual(store.recentFiveHistory.first?.visitCount, 2)
        XCTAssertEqual(store.recentHistory(matching: "terminal", limit: 5).map(\.displayTitle), ["Terminal Dev Console"])

        // Reloading from UserDefaults preserves the exact top-5 history across app launches
        let reloaded = WebPreviewStore(defaults: defaults)
        XCTAssertEqual(reloaded.recentFiveHistory.count, 5)
        XCTAssertEqual(reloaded.recentFiveHistory.first?.displayTitle, "Terminal Dev Console")

        // Removing one item and clearing history persist cleanly
        if let firstID = reloaded.recentFiveHistory.first?.id {
            reloaded.removeHistoryItem(id: firstID)
        }
        XCTAssertEqual(reloaded.recentFiveHistory.first?.displayTitle, "Service 55")
        reloaded.clearHistory()
        XCTAssertTrue(reloaded.visitHistory.isEmpty)
        XCTAssertTrue(WebPreviewStore(defaults: defaults).visitHistory.isEmpty)
    }

    func testEntryContextFormattingAndLeakFreeUserPromptCleaning() {
        let paneID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let rawUserText = "在这个设计预览窗口打开 Terminal dev 的页面"

        // Standard conversation injects zero entry context
        XCTAssertEqual(
            WebPreviewPromptFormatter.composeSubmissionPrompt(
                userText: rawUserText,
                entrySurface: .standardConversation,
                pageURL: nil
            ),
            rawUserText
        )

        // Design Preview injects structured `[Loop Entry Context]` with pane_id & `loop-job preview` instructions
        let previewWire = WebPreviewPromptFormatter.composeSubmissionPrompt(
            userText: rawUserText,
            entrySurface: .designPreview(paneID: paneID, isSplit: false),
            pageURL: "",
            viewportPreset: .responsive
        )
        XCTAssertTrue(previewWire.contains("[Loop Entry Context]"))
        XCTAssertTrue(previewWire.contains("layout: single_pane, pane_id: 11111111-2222-3333-4444-555555555555"))
        XCTAssertTrue(previewWire.contains("Current Preview Page: blank"))
        XCTAssertTrue(previewWire.contains("loop-job preview open"))

        // UI bubbles, TaskTitleFormatter, and ChatTranscriptBuilder strip `[Loop Entry Context]` completely
        XCTAssertEqual(WebPreviewPromptFormatter.cleanUserPrompt(from: previewWire), rawUserText)
        XCTAssertEqual(TaskTitleFormatter.distill(previewWire), "在这个设计预览窗口打开 Terminal dev 的页面")
        XCTAssertEqual(ChatTranscriptBuilder.stripInjectedLoopPromptPrefix(previewWire), rawUserText)

        // Trailing attachment blocks remain intact when `[Loop Entry Context]` is stripped
        let withAttachments = "\(previewWire)\n\n📎 screenshot.png"
        XCTAssertEqual(
            WebPreviewPromptFormatter.cleanUserPrompt(from: withAttachments),
            "\(rawUserText)\n\n📎 screenshot.png"
        )
    }

    @MainActor
    func testProcessRemotePreviewCommandsDrivesTargetPaneAndSuppressesHistoricalReplay() throws {
        let suiteName = "loop.tests.webpreview.remotecmd.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let launchDate = Date(timeIntervalSince1970: 1_800_000_000)
        let iso = ISO8601DateFormatter()
        let oldTimestamp = iso.string(from: launchDate.addingTimeInterval(-120))
        let liveTimestamp = iso.string(from: launchDate.addingTimeInterval(5))

        let monitor = MonitorStore()
        let workspace = WorkspaceStore(defaults: defaults)
        let webPreview = WebPreviewStore(defaults: defaults, launchDate: launchDate)

        let paneID = workspace.openDesignPreviewTab()
        webPreview.activateTab(id: paneID)

        func makeTask(ref: String, command: WebPreviewCommand) throws -> ObservedTask {
            let payload: [String: Any] = [
                "schema_version": "1",
                "task_ref": ref,
                "execution_ref": "exe_1",
                "project": "/Users/tinzleung/github/Terminal",
                "title": "打开 Terminal dev 页面",
                "host": "imac",
                "state": "RUNNING",
                "stage": "RUNNING",
                "execution_state": "RUNNING",
                "execution_stage": "RUNNING",
                "model": ["logical": "gemini-4-neon-high", "resolved": "gemini-4-neon-high"],
                "current_activity": ["kind": "event", "label": "Design Preview updated"],
                "timestamps": ["observed_at": liveTimestamp],
                "codex_running": true,
                "retry_required": false,
                "mutation_boundary": [
                    "observer_read_only": true,
                    "allowed_actions": [],
                    "authority_status": "LIVE",
                ],
                "routing": [
                    "host": ["identifier": "imac", "status": "BOUND"],
                    "surface": ["identifier": "tmux", "status": "BOUND"],
                    "provider": ["identifier": "agy", "status": "BOUND"],
                    "transport": ["identifier": "local", "status": "BOUND"],
                ],
                "phases": [],
                "progress_basis": "none",
                "recent_events": [
                    "items": [],
                    "next_cursor": "0",
                    "has_more": false,
                    "coverage": "complete",
                ],
                "host_operations": [],
                "host_operations_has_more": false,
                "artifacts": [],
                "artifacts_status": "none",
                "menu_state": "active",
                "web_preview_command": [
                    "command_id": command.commandId,
                    "action": command.action,
                    "url": command.url as Any,
                    "pane_id": command.paneId as Any,
                    "viewport": command.viewport as Any,
                    "issued_at": command.issuedAt as Any,
                ],
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(ObservedTask.self, from: data)
        }

        // 1. Historical command older than app launchDate must be suppressed (never replayed on startup)
        let historicalTask = try makeTask(
            ref: "tsk_hist_1",
            command: WebPreviewCommand(
                commandId: "wp_old_001",
                action: "open",
                url: ":3999",
                paneId: paneID.uuidString.lowercased(),
                viewport: "mobile",
                issuedAt: oldTimestamp
            )
        )
        webPreview.processRemotePreviewCommands(tasks: [historicalTask], monitor: monitor, workspace: workspace)
        XCTAssertNil(webPreview.tab(for: paneID).resolvedURL)
        XCTAssertEqual(webPreview.tab(for: paneID).viewportPreset, .responsive)

        // 2. Fresh live command opens target URL + updates viewport + binds taskRef to the Design Preview pane
        let liveTask = try makeTask(
            ref: "tsk_live_2",
            command: WebPreviewCommand(
                commandId: "wp_live_002",
                action: "open",
                url: ":3003/terminal",
                paneId: paneID.uuidString.lowercased(),
                viewport: "tablet",
                issuedAt: liveTimestamp
            )
        )
        webPreview.processRemotePreviewCommands(tasks: [historicalTask, liveTask], monitor: monitor, workspace: workspace)
        XCTAssertEqual(webPreview.tab(for: paneID).resolvedURL?.port, 3003)
        XCTAssertEqual(webPreview.tab(for: paneID).resolvedURL?.path, "/terminal")
        XCTAssertEqual(webPreview.tab(for: paneID).viewportPreset, .tablet)
        XCTAssertEqual(webPreview.boundTaskRef(for: paneID), "tsk_live_2")
        XCTAssertEqual(webPreview.recentFiveHistory.first?.urlString, webPreview.tab(for: paneID).urlString)
    }

    @MainActor
    func testDocumentCommitClearsStaleConsoleErrorsOnReloadAndPreservesOrClearsPinsByRoute() {
        let suiteName = "loop.tests.webpreview.commit.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = WebPreviewStore(defaults: defaults)
        let activeTabID = store.activeTabID
        store.ensureTab(id: activeTabID)
        let bgTabID = UUID()
        store.ensureTab(id: bgTabID)

        let pin = PinnedDOMElement(
            index: 1,
            tabID: activeTabID,
            pageURL: "http://192.168.3.171:3003/",
            selector: "#hero-title",
            tagName: "div",
            comment: "微调字重"
        )
        store.restorePins([pin], for: activeTabID)
        store.recordConsoleError(
            WebConsoleEntry(
                level: "unhandledrejection",
                message: "Unhandled Rejection: ChunkLoadError: Failed to load chunk /_next/static/chunks/hmr-client.js"
            ),
            for: activeTabID
        )
        store.recordConsoleError(
            WebConsoleEntry(level: "error", message: "Background tab error"),
            for: bgTabID
        )
        store.attachConsoleErrors = true

        // 1. Background tab commit clears only background tab's errors without untoggling active tab attachment
        store.handleDocumentCommitted(tabID: bgTabID, originOrPathChanged: false)
        XCTAssertTrue(store.consoleErrors(for: bgTabID).isEmpty)
        XCTAssertEqual(store.consoleErrors(for: activeTabID).count, 1)
        XCTAssertTrue(store.attachConsoleErrors)

        // 2. Same-URL reload commit clears stale console errors (e.g. pre-reload aborted ChunkLoadError)
        //    and resets attachConsoleErrors while preserving same-route pins
        store.handleDocumentCommitted(tabID: activeTabID, originOrPathChanged: false)
        XCTAssertTrue(store.consoleErrors(for: activeTabID).isEmpty)
        XCTAssertFalse(store.attachConsoleErrors)
        XCTAssertEqual(store.pins(for: activeTabID).count, 1)

        // 3. Cross-route commit clears both console errors and pins
        store.recordConsoleError(
            WebConsoleEntry(level: "error", message: "Transient route error"),
            for: activeTabID
        )
        store.attachConsoleErrors = true
        store.handleDocumentCommitted(tabID: activeTabID, originOrPathChanged: true)
        XCTAssertTrue(store.consoleErrors(for: activeTabID).isEmpty)
        XCTAssertFalse(store.attachConsoleErrors)
        XCTAssertTrue(store.pins(for: activeTabID).isEmpty)
    }

    func testInspectorScriptGuardsConsoleTapAgainstPagehideTeardownNoise() {
        XCTAssertTrue(WebInspectorScript.source.contains("var isPageUnloading = false;"))
        XCTAssertTrue(WebInspectorScript.source.contains("if (isPageUnloading) return;"))
        XCTAssertTrue(WebInspectorScript.source.contains("window.addEventListener(\"pagehide\""))
        XCTAssertTrue(WebInspectorScript.source.contains("window.addEventListener(\"pageshow\""))
    }

    func testDispatchClientDisablesSSHControlPersistAndBoundsHungOrGrandchildPipeProcesses() {
        // 1. OpenSSH ControlMaster/ControlPersist must be disabled so background `[mux]` daemons
        //    never inherit stderr pipes and block follow-up submission for 120 seconds.
        let sshArgs = DispatchClient.sshArgs(timeout: 8, alias: "imac", command: "echo ok")
        XCTAssertTrue(sshArgs.contains("ControlMaster=no"))
        XCTAssertTrue(sshArgs.contains("ControlPath=none"))
        XCTAssertFalse(sshArgs.contains { $0.contains("ControlPersist") })

        // 2. Large stdin (> 256 KB, exceeding the 64 KB macOS pipe buffer) + stdout/stderr echo
        //    must drain concurrently without deadlocking.
        let payload = Data(repeating: 0x41, count: 320 * 1024)
        let echoOut = DispatchClient.runProcess(
            executable: "/bin/sh",
            arguments: ["-c", "wc -c | tr -d ' '; echo stderr_ok >&2"],
            stdinData: payload,
            timeoutSeconds: 5
        )
        XCTAssertEqual(echoOut.status, 0)
        XCTAssertEqual(echoOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "\(320 * 1024)")
        XCTAssertTrue(echoOut.stderr.contains("stderr_ok"))

        // 3. Background grandchild inheriting stdout/stderr after direct child exits must return
        //    within <= 2.5s instead of hanging until the grandchild exits.
        let forkStart = Date()
        let forkOut = DispatchClient.runProcess(
            executable: "/bin/sh",
            arguments: ["-c", "(sleep 30) & echo parent_done"],
            stdinData: nil,
            timeoutSeconds: 5
        )
        XCTAssertEqual(forkOut.status, 0)
        XCTAssertTrue(forkOut.stdout.contains("parent_done"))
        XCTAssertLessThan(Date().timeIntervalSince(forkStart), 2.5)

        // 4. Hung direct child is terminated by watchdog with status -124 inside bounded timeout.
        let timeoutStart = Date()
        let timedOut = DispatchClient.runProcess(
            executable: "/bin/sh",
            arguments: ["-c", "sleep 30"],
            stdinData: nil,
            timeoutSeconds: 0.8
        )
        XCTAssertEqual(timedOut.status, -124)
        XCTAssertLessThan(Date().timeIntervalSince(timeoutStart), 2.5)
    }
}

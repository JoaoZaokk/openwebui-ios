import XCTest
import WebKit
@testable import OpenWebUI

/// An `svg` block in a reply is drawn by itself, 0.7 s after it stops changing,
/// in a web view with JavaScript on. The model's code went into that page as
/// is: a `<script>` or an `onload` in it ran, and could reach any address —
/// the LAN over plain HTTP included. A model talked into it by a web page it
/// searched, or a file it read, is enough. Found by an adversarial review on
/// 2026-12-07 (G13).
@MainActor
final class RichBlockSecurityTests: XCTestCase {

    /// Records what pages post to `size` — the app's own channel, which a script
    /// in the drawn code could otherwise use too.
    private final class Recorder: NSObject, WKScriptMessageHandler {
        var values: [Double] = []
        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            if let n = message.body as? Double ?? (message.body as? Int).map(Double.init) { values.append(n) }
        }
    }

    private func render(_ html: String, delegate: WKNavigationDelegate? = nil,
                        for seconds: Double = 4) async -> (values: [Double], url: URL?) {
        let rec = Recorder()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(rec, name: "size")
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 400), configuration: config)
        view.navigationDelegate = delegate
        view.loadHTMLString(html, baseURL: RichBlock.resourceBase)
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        let url = view.url
        config.userContentController.removeScriptMessageHandler(forName: "size")
        return (rec.values, url)
    }

    func testScriptsInAnSvgFromTheModelDoNotRun() async {
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="100" height="50" onload="window.webkit.messageHandlers.size.postMessage(888888)">
        <script>window.webkit.messageHandlers.size.postMessage(777777)</script>
        <rect width="100" height="50" fill="red"/></svg>
        """
        let page = RichBlock.page(.svg, code: svg, theme: Theme.named("openwebui"))
        let got = await render(page).values
        XCTAssertFalse(got.contains(777777), "a <script> inside the model's svg ran")
        XCTAssertFalse(got.contains(888888), "an onload inside the model's svg ran")
        XCTAssertTrue(got.contains { $0 > 0 && $0 < 10_000 }, "the svg no longer reports its height: \(got)")
    }

    func testMermaidStillDraws() async {
        let page = RichBlock.page(.mermaid, code: "graph TD; A-->B", theme: Theme.named("openwebui"))
        let got = await render(page, for: 6).values
        XCTAssertTrue(got.contains { $0 > 0 }, "mermaid did not draw under the page's policy: \(got)")
        XCTAssertFalse(got.contains(-1), "mermaid failed under the page's policy")
    }

    /// A navigation the page asks for itself (`location.href = …`, a meta
    /// refresh) arrives as `.other`, the same kind as the page's own load — and
    /// `.other` was all the policy looked at. Decided here without the network,
    /// which made a timed version of this test pass by luck.
    private final class Action: WKNavigationAction {
        let url: URL?
        let kind: WKNavigationType
        init(_ url: URL?, _ kind: WKNavigationType = .other) { self.url = url; self.kind = kind }
        override var request: URLRequest { URLRequest(url: url ?? URL(string: "about:blank")!) }
        override var navigationType: WKNavigationType { kind }
    }

    private func decision(_ action: WKNavigationAction) -> WKNavigationActionPolicy {
        let coordinator = WebSnippet(html: "", height: .constant(0), failed: .constant(false)).makeCoordinator()
        var got: WKNavigationActionPolicy = .allow
        coordinator.webView(WKWebView(), decidePolicyFor: action) { got = $0 }
        return got
    }

    func testOnlyThePageItselfLoadsNothingNavigatesAway() {
        XCTAssertEqual(decision(Action(RichBlock.resourceBase)), .allow, "the page's own load was refused")
        XCTAssertEqual(decision(Action(URL(string: "about:blank"))), .allow)
        XCTAssertEqual(decision(Action(URL(string: "https://example.com/away"))), .cancel,
                       "a script in the page could navigate the web view anywhere")
        XCTAssertEqual(decision(Action(URL(string: "http://192.168.0.1/admin"))), .cancel)
        XCTAssertEqual(decision(Action(URL(string: "https://example.com"), .linkActivated)), .cancel)
    }
}

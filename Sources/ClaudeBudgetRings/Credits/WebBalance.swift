import AppKit
import os
import WebKit

/// Where a provider shows its balance on the web, for providers whose API keys
/// can't read it (OpenAI, Mistral).
struct WebBalanceSource: Sendable {
    let name: String
    /// Opened in the sign-in window; lands back here once signed in.
    let signInURL: URL
    /// Loaded out of sight for each refresh.
    let refreshURL: URL
    /// Hosts that mean the session is good. Anything else (a login page) means signed out.
    let signedInHosts: Set<String>
    /// Sites whose cookies "Sign Out" removes.
    let siteDomains: [String]
    /// Runs at document start. Calls `post(jsonText)` with the balance response.
    let script: String

    /// The API has no balance endpoint for API or admin keys: `credit_grants` answers 403
    /// "must be made with a session key". Its session is a bearer token the dashboard
    /// fetches, so rather than handle it, wrap fetch and XHR and keep the dashboard's
    /// own `credit_grants` response.
    static let openAI = WebBalanceSource(
        name: "OpenAI",
        signInURL: URL(string: "https://platform.openai.com/settings/organization/billing/overview")!,
        refreshURL: URL(string: "https://platform.openai.com/settings/organization/billing/overview")!,
        signedInHosts: ["platform.openai.com"],
        siteDomains: ["openai.com", "chatgpt.com"],
        script: """
        const match = u => /\\/dashboard\\/billing\\/credit_grants/.test(String(u || ''));
        const apiPath = u => { try { const p = new URL(String(u), location.href); return p.host === 'api.openai.com' ? p.pathname : null; } catch (e) { return null; } };
        const origFetch = window.fetch;
        window.fetch = async function (...args) {
          const url = args[0] && args[0].url ? args[0].url : args[0];
          const path = apiPath(url);
          if (path) trace('fetch ' + path);
          const response = await origFetch.apply(this, args);
          if (path) trace('-> ' + response.status + ' ' + path);
          try { if (match(url) && response.ok) response.clone().text().then(post); } catch (e) {}
          return response;
        };
        const open = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, url, ...rest) {
          if (match(url)) this.addEventListener('load', () => { if (this.status === 200) post(this.responseText); });
          return open.call(this, method, url, ...rest);
        };
        """)

    /// The admin console authenticates its API with the `mistral.ai` session cookie,
    /// so a same-origin request to the credits endpoint works as soon as the page
    /// starts, without waiting for the console to render.
    static let mistral = WebBalanceSource(
        name: "Mistral",
        signInURL: URL(string: "https://admin.mistral.ai/organization/billing")!,
        refreshURL: URL(string: "https://admin.mistral.ai/api/billing/credits")!,
        signedInHosts: ["admin.mistral.ai"],
        siteDomains: ["mistral.ai"],
        script: """
        if (location.host === 'admin.mistral.ai') {
          trace('fetch /api/billing/credits');
          fetch('/api/billing/credits', { credentials: 'include', headers: { Accept: 'application/json' } })
            .then(r => { trace('-> ' + r.status + ' /api/billing/credits'); return r.ok ? r.text() : null; })
            .then(t => { if (t && /^\\s*[\\[{]/.test(t)) post(t); })
            .catch(e => trace('credits failed: ' + e));
        }
        """)
}

/// Reads a provider's balance through the app's own web sign-in.
///
/// The app keeps its own session (cookies in the default WebKit store). A refresh
/// loads the provider's page in a hidden web view, and a script injected at
/// document start hands back the balance response; the app never sees the session
/// itself. Replace a source with an API call once its provider ships a balance endpoint.
@MainActor
final class WebBalance: NSObject {
    static let openAI = WebBalance(.openAI)
    static let mistral = WebBalance(.mistral)

    let source: WebBalanceSource

    private static let messageName = "balance"
    private static let traceName = "balanceTrace"
    private static let log = Logger(subsystem: "com.domkits.claude-budget-rings", category: "web-balance")
    /// Set by `--web-balance` to print each step.
    static var trace: ((String) -> Void)?
    /// A hidden page gets low priority, and on a busy Mac a dashboard can stall
    /// for half a minute before it asks for the balance.
    private static let timeout: TimeInterval = 120

    private var webView: WKWebView?
    private var signInWindow: NSWindow?
    private var waiters: [CheckedContinuation<Data, Error>] = []
    private var timeoutTask: Task<Void, Never>?
    /// Called once a sign-in window has read a balance.
    private var onSignedIn: ((Data) -> Void)?

    init(_ source: WebBalanceSource) {
        self.source = source
    }

    private var script: String {
        """
        (() => {
          const post = body => { try { window.webkit.messageHandlers.\(Self.messageName).postMessage(body); } catch (e) {} };
          const trace = msg => { try { window.webkit.messageHandlers.\(Self.traceName).postMessage(String(msg)); } catch (e) {} };
          trace('script start on ' + location.host + ', visibility=' + document.visibilityState);
          \(source.script)
        })();
        """
    }

    /// Loads the provider's page out of sight and returns the raw balance JSON.
    /// Concurrent callers share one load.
    func fetch() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
            if webView == nil { load(visible: false) }
        }
    }

    /// Opens a window on the billing page so the user can sign in. Calls
    /// `completion` with the first balance the page loads, then closes itself.
    func signIn(completion: @escaping (Data) -> Void) {
        onSignedIn = completion
        if let signInWindow {
            signInWindow.makeKeyAndOrderFront(nil)
        } else {
            finish(.failure(CreditFetchError.signedOut))
            load(visible: true)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Forgets the session.
    func signOut() async {
        let store = WKWebsiteDataStore.default()
        let records = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        let site = records.filter { record in source.siteDomains.contains { record.displayName.contains($0) } }
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: site)
    }

    private func load(visible: Bool) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        // Identify as Safari: Google refuses to sign in inside unnamed embedded browsers.
        config.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.add(WeakMessageHandler(self), name: Self.messageName)
        controller.add(WeakMessageHandler(self), name: Self.traceName)
        config.userContentController = controller

        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 760), configuration: config)
        view.navigationDelegate = self
        webView = view

        if visible {
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = "Sign in to \(source.name)"
            window.contentView = view
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            window.makeKeyAndOrderFront(nil)
            signInWindow = window
            view.load(URLRequest(url: source.signInURL))
        } else {
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.timeout))
                guard !Task.isCancelled else { return }
                self?.finish(.failure(CreditFetchError.timedOut))
            }
            view.load(URLRequest(url: source.refreshURL))
        }
    }

    fileprivate func note(_ message: String) {
        Self.log.info("\(self.source.name, privacy: .public): \(message, privacy: .public)")
        Self.trace?(message)
    }

    fileprivate func received(_ data: Data) {
        note("balance received (\(data.count) bytes)")
        if let onSignedIn {
            self.onSignedIn = nil
            onSignedIn(data)
            // Leave the page on screen for a moment so the sign-in visibly worked.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.signInWindow?.close()
            }
        }
        finish(.success(data))
    }

    private func finish(_ result: Result<Data, Error>) {
        timeoutTask?.cancel()
        timeoutTask = nil
        if signInWindow == nil { tearDown() }
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume(with: result) }
    }

    private func tearDown() {
        // Detach first: stopLoading() reports a cancelled navigation to the delegate
        // before it returns, and that used to re-enter here and free the view mid-call.
        guard let view = webView else { return }
        webView = nil
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageName)
        view.configuration.userContentController.removeScriptMessageHandler(forName: Self.traceName)
        view.stopLoading()
    }
}

extension WebBalance: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            note("didFinish \(webView.url?.host ?? "?")\(webView.url?.path ?? "")")
            // A signed-out session lands on the login page instead.
            guard signInWindow == nil, let host = webView.url?.host else { return }
            guard source.signedInHosts.contains(host) else { return finish(.failure(CreditFetchError.signedOut)) }
            // A refresh URL that is itself the JSON endpoint: read the document directly,
            // in case the injected script didn't run on a plain-text page.
            guard webView.url?.path == source.refreshURL.path else { return }
            webView.evaluateJavaScript("document.body ? document.body.innerText : ''") { [weak self] result, _ in
                MainActor.assumeIsolated {
                    guard let text = result as? String, text.range(of: #"^\s*[\[{]"#, options: .regularExpression) != nil,
                          !(self?.waiters.isEmpty ?? true) else { return }
                    self?.received(Data(text.utf8))
                }
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { if signInWindow == nil { finish(.failure(error)) } }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { if signInWindow == nil { finish(.failure(error)) } }
    }
}

extension WebBalance: NSWindowDelegate {
    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            signInWindow = nil
            onSignedIn = nil
            finish(.failure(CreditFetchError.signedOut))
        }
    }
}

/// WKUserContentController retains its handlers; this breaks the cycle.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WebBalance?
    init(_ target: WebBalance) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let name = message.name
        let body = message.body as? String
        MainActor.assumeIsolated {
            if name == "balance" {
                if let data = body?.data(using: .utf8) { target?.received(data) }
            } else {
                target?.note(body ?? "?")
            }
        }
    }
}

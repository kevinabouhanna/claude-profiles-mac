// Signing an account in again from the app (#84), through `cswap login <n>`.
//
// cswap runs Claude Code's own sign-in in a scratch profile, so the login Claude Code is using
// stays as it is (unless it's the one that's dead), and reads the code back on its standard
// input. The app shows the sign-in page in a window with throwaway storage, like a private
// browser window, so it doesn't matter which account Safari or Chrome is signed in to; when the
// page hands back its code, the app passes it to cswap. The app never sees the login itself.
import AppKit
import OSLog
import WebKit

let signInLog = Logger(subsystem: "com.kevinabouhanna.ClaudeProfiles", category: "signin")

extension Account {
    /// cswap can't renew this account's login: only signing in again fixes it.
    var needsSignIn: Bool { usageStatus == "relogin_required" }
}

enum SignInText {
    /// `cswap login <n>` replaces a dead saved login in place from 1.6 (it came in 1.2).
    static let minimumCswap = [1, 6, 0]

    /// "cswap 1.7.0" → [1, 7, 0].
    static func version(_ text: String) -> [Int]? {
        guard let match = text.firstMatch(of: #/(\d+)\.(\d+)(?:\.(\d+))?/#) else { return nil }
        return [Int(match.1) ?? 0, Int(match.2) ?? 0, match.3.flatMap { Int($0) } ?? 0]
    }

    static func isNewEnough(_ version: [Int]) -> Bool {
        version.lexicographicallyPrecedes(minimumCswap) == false
    }

    /// The sign-in link Claude Code prints. It comes inside a terminal hyperlink, so it ends at
    /// the escape that follows it.
    static func link(in output: String) -> URL? {
        for match in output.matches(of: #/https:\/\/[^\s\u{1B}\u{07}]+/#) {
            guard let url = URL(string: String(match.output)), let host = url.host?.lowercased() else { continue }
            if ["claude.ai", "claude.com", "anthropic.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
                return url
            }
        }
        return nil
    }

    /// The code Claude Code asks for, from the page the sign-in ends on (its address ends in
    /// `/oauth/code/callback`, on Anthropic's own site), which shows it as `code#state`. No other
    /// address counts: the authorize link itself has `code=true` and a `state`, and Google's
    /// callback carries Google's code (code review of #85). A `localhost` callback is Claude
    /// Code's own, which it takes by itself.
    static func code(from url: URL) -> String? {
        guard url.scheme == "https", let host = url.host?.lowercased(),
              ["claude.ai", "claude.com", "anthropic.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }),
              url.path.hasSuffix("/oauth/code/callback"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty,
              let state = items.first(where: { $0.name == "state" })?.value, !state.isEmpty
        else { return nil }
        return "\(code)#\(state)"
    }

    /// cswap's own explanation of a failed sign-in, without the link or anything secret.
    static func reason(_ output: String) -> String? {
        let lines = CLI.Result(ok: false, out: Data(output.utf8)).text.split(separator: "\n").map(String.init)
        if let error = lines.last(where: { $0.hasPrefix("Error:") }) {
            return error.dropFirst("Error:".count).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }
}

// MARK: - The cswap process

/// One `cswap login <n>`. Lives until cswap exits; `cancel()` makes it exit, and cswap then
/// removes its scratch profile (rule 5: nothing outlives the window that started it).
@MainActor
final class SignInSession {
    enum Outcome: Equatable {
        case signedIn
        case cancelled
        case failed(String)
    }

    private let process = Process()
    private let input = Pipe()
    private var output = ""
    private var linkFound = false
    private var codeSent = false
    private var finished = false
    private let onLink: (URL) -> Void
    private let onExit: (Outcome) -> Void

    init(number: Int, onLink: @escaping (URL) -> Void, onExit: @escaping (Outcome) -> Void) {
        self.onLink = onLink
        self.onExit = onExit
        process.executableURL = CLI.cswap.map { URL(fileURLWithPath: $0) }
        process.arguments = ["login", String(number)]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        env["NO_COLOR"] = "1"
        process.environment = env
        // A pipe, held open: the code goes in once the page hands it back.
        process.standardInput = input
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor in self?.received(text) }
        }
        process.terminationHandler = { [weak self] p in
            let status = p.terminationStatus
            let killed = p.terminationReason == .uncaughtSignal
            Task { @MainActor in
                // Whatever is still in the pipe arrives first.
                try? await Task.sleep(for: .milliseconds(200))
                self?.exited(status, killed: killed)
            }
        }
    }

    func start() {
        guard CLI.cswap != nil else { exited(127, killed: false); return }
        do { try process.run() } catch {
            output += "Error: \(error.localizedDescription)"
            exited(1, killed: false)
            return
        }
        signInLog.info("Sign-in started (cswap login, pid \(self.process.processIdentifier))")
        // A sign-in nobody finishes doesn't wait forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 900) { [weak self] in
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    var isRunning: Bool { process.isRunning }

    /// Hands cswap the code the page showed. Only once: a second code would be read as the
    /// answer to nothing.
    func send(code: String) {
        guard !codeSent, process.isRunning else { return }
        codeSent = true
        // cswap may have exited a moment ago: a write to its closed pipe must fail quietly,
        // not raise SIGPIPE and end the app (code review of #85).
        let handle = input.fileHandleForWriting
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
        do {
            try handle.write(contentsOf: Data((code + "\n").utf8))
            signInLog.info("Sign-in code passed to cswap")
        } catch {
            signInLog.error("Couldn't pass the sign-in code to cswap: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Ctrl-C, as in a terminal: cswap stops Claude Code's sign-in and removes its scratch
    /// profile. If it hasn't gone in 5 seconds, it's ended, and Claude Code's sign-in under it
    /// too, so nothing is left running; the next sign-in clears the scratch profile.
    func cancel() {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        kill(pid, SIGINT)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [process] in
            guard process.isRunning else { return }
            let children = CLI.run("/usr/bin/pgrep", ["-P", String(pid)], mergeStderr: false, timeout: 10).text
            for child in children.split(separator: "\n").compactMap({ Int32($0) }) { kill(child, SIGTERM) }
            process.terminate()
            signInLog.error("Sign-in didn't stop on Ctrl-C; ended it")
        }
    }

    private func received(_ text: String) {
        output += text
        if !linkFound, let url = SignInText.link(in: output) {
            linkFound = true
            onLink(url)
        }
    }

    private func exited(_ status: Int32, killed: Bool) {
        guard !finished else { return }
        finished = true
        try? input.fileHandleForWriting.close()
        let outcome: Outcome
        if status == 0, output.contains("Updated credentials") || output.contains("Added Account") {
            outcome = .signedIn
        } else if killed || output.contains("Sign-in cancelled") {
            outcome = .cancelled
        } else if status == 0, output.contains("was kept") {
            outcome = .failed("This account's login still works, so it was kept. Nothing was changed.")
        } else {
            outcome = .failed(SignInText.reason(output) ?? "The sign-in didn't finish. Nothing was changed.")
        }
        switch outcome {
        case .signedIn: signInLog.info("Sign-in finished: account signed in again")
        case .cancelled: signInLog.info("Sign-in cancelled")
        case .failed(let why): signInLog.error("Sign-in failed (exit \(status)): \(why, privacy: .public)")
        }
        onExit(outcome)
    }
}

// MARK: - The window

/// The sign-in page, in a window of its own, on storage that's thrown away when it closes.
@MainActor
final class SignInWindow: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    /// cswap runs one sign-in at a time, so the app shows one window at a time (code review
    /// of #85).
    private static var current: SignInWindow?

    private let account: Account
    private let window: NSWindow
    private let note: NSTextField
    private let web: WKWebView
    private let codeField = NSTextField()
    private let codeButton = NSButton()
    private let actionButton = NSButton()
    private var popups: [NSWindow] = []
    private var session: SignInSession?
    private var done = false

    static func show(for account: Account) {
        if let existing = current {
            NSApp.activate()
            existing.window.makeKeyAndOrderFront(nil)
            if existing.account.number != account.number {
                existing.say("Finish or close this sign-in for \(existing.who) first: one account signs in at a time.", problem: true)
            }
            return
        }
        let sheet = SignInWindow(account: account)
        current = sheet
        NSApp.activate()
        sheet.window.makeKeyAndOrderFront(nil)
        sheet.begin()
    }

    private init(account: Account) {
        self.account = account
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()  // a private window: nothing kept, nothing shared
        config.applicationNameForUserAgent = ConsoleSignInWindow.userAgentSuffix
        web = WKWebView(frame: .zero, configuration: config)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 760),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false
        )
        note = NSTextField(wrappingLabelWithString: "")
        super.init()
        window.title = "Sign In to \(account.displayName)"
        window.isReleasedWhenClosed = false
        window.delegate = self

        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        codeField.placeholderString = "Or paste the code the page shows"
        codeField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        codeField.target = self
        codeField.action = #selector(pasteCode)
        codeButton.title = "Continue"
        codeButton.bezelStyle = .push
        codeButton.controlSize = .small
        codeButton.target = self
        codeButton.action = #selector(pasteCode)
        actionButton.bezelStyle = .push
        actionButton.controlSize = .small
        actionButton.target = self
        actionButton.isHidden = true

        let content = NSView()
        for view in [note, actionButton, web, codeField, codeButton] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        window.contentView = content
        NSLayoutConstraint.activate([
            note.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            note.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            note.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -12),
            actionButton.centerYAnchor.constraint(equalTo: note.centerYAnchor),
            actionButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            web.topAnchor.constraint(equalTo: note.bottomAnchor, constant: 10),
            web.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            codeField.topAnchor.constraint(equalTo: web.bottomAnchor, constant: 10),
            codeField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            codeField.trailingAnchor.constraint(equalTo: codeButton.leadingAnchor, constant: -8),
            codeField.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            codeButton.centerYAnchor.constraint(equalTo: codeField.centerYAnchor),
            codeButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
        ])
        window.center()
        web.navigationDelegate = self
        web.uiDelegate = self
    }

    private var who: String { account.email ?? account.displayName }

    private func say(_ text: String, problem: Bool = false, action: (title: String, selector: Selector)? = nil) {
        note.stringValue = text
        note.textColor = problem ? .systemOrange : .secondaryLabelColor
        actionButton.isHidden = action == nil
        if let action {
            actionButton.title = action.title
            actionButton.action = action.selector
        }
    }

    /// Checks cswap is new enough, then starts the sign-in.
    private func begin() {
        say("Getting the sign-in page ready…")
        codeField.isEnabled = false
        codeButton.isEnabled = false
        Task.detached {
            let version = SignInText.version(CLI.run(CLI.cswap, ["--version"], timeout: 30).text)
            await MainActor.run { [weak self] in
                guard let self, !self.done else { return }
                if CLI.cswap == nil {
                    self.say("claude-swap isn't installed, so there's nothing to sign in with.", problem: true)
                } else if let version, SignInText.isNewEnough(version) {
                    self.startSession()
                } else {
                    let have = version.map { $0.map(String.init).joined(separator: ".") } ?? "an older version"
                    self.say(
                        "Signing in from here needs claude-swap 1.6 or later; this Mac has \(have).",
                        problem: true, action: ("Update claude-swap", #selector(self.updateCswap))
                    )
                }
            }
        }
    }

    @objc private func updateCswap() {
        say("Updating claude-swap…")
        actionButton.isHidden = true
        signInLog.info("Updating claude-swap for sign-in")
        Task.detached {
            let result = CLI.run(CLI.cswap, ["upgrade"], timeout: 300)
            await MainActor.run { [weak self] in
                guard let self, !self.done else { return }
                if result.ok {
                    self.begin()
                } else {
                    self.say("Couldn't update claude-swap. In Terminal: cswap upgrade\n\n\(result.text)", problem: true,
                             action: ("Try Again", #selector(self.updateCswap)))
                }
            }
        }
    }

    private func startSession() {
        say("""
            Sign in as \(who), the way you sign in to claude.ai (Google is fine). This window is \
            private: whichever account your browser uses doesn't matter. Claude Profiles never sees \
            your password, and the window closes by itself once you're in.
            """)
        let session = SignInSession(number: account.number, onLink: { [weak self] url in
            self?.web.load(URLRequest(url: url))
            self?.codeField.isEnabled = true
            self?.codeButton.isEnabled = true
        }, onExit: { [weak self] outcome in
            self?.ended(outcome)
        })
        self.session = session
        session.start()
    }

    private func ended(_ outcome: SignInSession.Outcome) {
        session = nil
        guard !done else { return }
        codeField.isEnabled = false
        codeButton.isEnabled = false
        switch outcome {
        case .signedIn:
            done = true
            Store.shared.refresh()
            window.close()
        case .cancelled:
            say("The sign-in was stopped. Nothing was changed.", action: ("Try Again", #selector(tryAgain)))
        case .failed(let why):
            say(why, problem: true, action: ("Try Again", #selector(tryAgain)))
        }
    }

    @objc private func tryAgain() {
        web.load(URLRequest(url: URL(string: "about:blank")!))
        codeField.stringValue = ""
        begin()
    }

    @objc private func pasteCode() {
        let code = codeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, let session else { return }
        session.send(code: code)
        codeField.isEnabled = false
        codeButton.isEnabled = false
        say("Finishing the sign-in…")
    }

    /// The page's last stop carries the code: it goes to cswap from here.
    private func look(at url: URL?) {
        guard let url, let code = SignInText.code(from: url), let session else { return }
        session.send(code: code)
        codeField.isEnabled = false
        codeButton.isEnabled = false
        say("Finishing the sign-in…")
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if webView === web { look(at: navigationAction.request.url) }
        return .allow
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        look(at: webView.url)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === web { look(at: webView.url) }
    }

    /// Sign-in pages that open a window of their own (Google's) get one, on the same storage.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 680), configuration: configuration)
        popup.uiDelegate = self
        let w = NSWindow(contentRect: popup.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.title = "Sign In"
        w.contentView = popup
        w.center()
        w.makeKeyAndOrderFront(nil)
        popups.append(w)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let w = popups.first(where: { $0.contentView === webView }) {
            w.close()
            popups.removeAll { $0 === w }
        }
    }

    func windowWillClose(_ notification: Notification) {
        done = true
        session?.cancel()
        popups.forEach { $0.close() }
        popups.removeAll()
        web.stopLoading()
        web.navigationDelegate = nil
        web.uiDelegate = nil
        if Self.current === self { Self.current = nil }
    }
}

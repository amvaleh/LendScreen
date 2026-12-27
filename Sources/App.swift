import AppKit
import Network

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!, stack = NSStackView()
    private var actions: [() -> Void] = []
    private var share: ShareService?, show: ShowService?
    private var item: NSStatusItem?, statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var pairListener: NWListener?, pairBrowser: NWBrowser?, exchange: PairingExchange?
    private let defaults = UserDefaults.standard

    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu(), appItem = NSMenuItem(), sub = NSMenu()
        sub.addItem(withTitle: "About LendScreen", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        sub.addItem(withTitle: "Hide LendScreen", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        sub.addItem(withTitle: "Quit LendScreen", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = sub; menu.addItem(appItem); NSApp.mainMenu = menu

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 340), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "LendScreen"; window.isReleasedWhenClosed = false; window.delegate = self
        stack.orientation = .vertical; stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 28, left: 32, bottom: 28, right: 32)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let v = window.contentView!
        v.addSubview(stack)
        NSLayoutConstraint.activate([stack.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: v.leadingAnchor), stack.trailingAnchor.constraint(equalTo: v.trailingAnchor)])
        window.center()

        // Resume whatever this Mac was doing last time.
        switch defaults.string(forKey: "role").flatMap(Role.init) {
        case .share? where Store.load(.share) != nil: startSharing()
        case .show? where Store.load(.show) != nil: startShowing()
        default: home()
        }
    }

    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows v: Bool) -> Bool {
        if !v && share == nil { window.makeKeyAndOrderFront(nil) }
        return true
    }
    func windowWillClose(_ n: Notification) { NSApp.terminate(nil) }

    // MARK: Screens

    private func page(_ title: String, _ text: String, code: String? = nil, _ buttons: [(String, () -> Void)]) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        actions = buttons.map(\.1)
        let t = NSTextField(labelWithString: title); t.font = .systemFont(ofSize: 20, weight: .semibold)
        stack.addArrangedSubview(t)
        if let code {
            let c = NSTextField(labelWithString: code); c.font = .monospacedDigitSystemFont(ofSize: 44, weight: .bold)
            stack.addArrangedSubview(c)
        }
        let b = NSTextField(wrappingLabelWithString: text); b.alignment = .center; b.textColor = .secondaryLabelColor
        b.preferredMaxLayoutWidth = 390
        stack.addArrangedSubview(b)
        for (i, x) in buttons.enumerated() {
            let n = NSButton(title: x.0, target: self, action: #selector(press)); n.tag = i; n.controlSize = .large
            stack.addArrangedSubview(n)
        }
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    @objc private func press(_ b: NSButton) { if actions.indices.contains(b.tag) { actions[b.tag]() } }

    private func home() {
        stopAll(); defaults.removeObject(forKey: "role")
        page("Use one Mac as a display for another", "Open LendScreen on both Macs, on the same network.", [
            ("Add a Screen to This Mac", { [weak self] in self?.choose(.share) }),
            ("Use This Mac as the Screen", { [weak self] in self?.choose(.show) }),
        ])
    }

    private func choose(_ r: Role) {
        guard let p = Store.load(r) else { pair(r); return }
        page(p.peer, "This Mac is already paired with \(p.peer).", [
            ("Connect", { [weak self] in r == .share ? self?.startSharing() : self?.startShowing() }),
            ("Pair with a Different Mac", { [weak self] in self?.pair(r) }),
            ("Back", { [weak self] in self?.home() }),
        ])
    }

    // MARK: Pairing

    private func pair(_ r: Role) {
        stopAll()
        let back = ("Cancel", { [weak self] in self?.home() } as () -> Void)
        let p = NWParameters(tls: nil, tcp: tcpOptions())
        if r == .share {
            page("Pair your Macs", "On the other Mac, open LendScreen and choose “Use This Mac as the Screen”, then pick this Mac.", [back])
            guard let l = try? NWListener(using: p) else { failed("Could not use the network."); return }
            l.service = .init(name: Host.current().localizedName ?? "Mac", type: pairingService)
            l.newConnectionHandler = { [weak self] c in
                guard let self, self.exchange == nil else { c.cancel(); return }
                self.run(PairingExchange(c, .share), .share)
            }
            l.stateUpdateHandler = { [weak self] s in if case .failed = s { self?.failed("Could not use the network.") } }
            l.start(queue: .main); pairListener = l
        } else {
            page("Looking for your other Mac…", "On the other Mac, open LendScreen and choose “Add a Screen to This Mac”.", [back])
            let b = NWBrowser(for: .bonjour(type: pairingService, domain: nil), using: NWParameters())
            b.browseResultsChangedHandler = { [weak self] found, _ in
                guard let self, self.exchange == nil else { return }
                let macs: [(String, () -> Void)] = found.compactMap { x in
                    guard case .service(let name, _, _, _) = x.endpoint else { return nil }
                    return (name, { [weak self] in self?.run(PairingExchange(NWConnection(to: x.endpoint, using: p), .show), .show) })
                }.sorted { $0.0 < $1.0 }.prefix(5).map { $0 }
                self.page(macs.isEmpty ? "Looking for your other Mac…" : "Choose your other Mac",
                          "On the other Mac, open LendScreen and choose “Add a Screen to This Mac”.", macs + [back])
            }
            b.start(queue: .main); pairBrowser = b
        }
    }

    private func run(_ e: PairingExchange, _ r: Role) {
        exchange = e
        e.onCode = { [weak self, weak e] code, name in
            self?.page("Do the codes match?", "Check that \(name) shows exactly this code. If it doesn’t, someone else may be trying to connect.", code: code, [
                ("The Codes Match", {
                    e?.confirm()
                    if self?.exchange === e { self?.page("Almost done", "Now confirm the code on \(name).", [("Cancel", { e?.cancel() })]) }
                }),
                ("They Don’t Match", { e?.cancel() }),
            ])
        }
        e.onDone = { [weak self] p in
            guard let self else { return }
            self.exchange = nil; self.stopPairing()
            guard let p else { self.failed("The Macs were not paired."); return }
            do { try Store.save(p, r) } catch { self.failed("Could not save the pairing."); return }
            r == .share ? self.startSharing() : self.startShowing()
        }
        e.start()
    }

    private func failed(_ why: String) {
        stopAll()
        page("Pairing stopped", why, [("Start Over", { [weak self] in self?.home() })])
    }

    private func stopPairing() { pairListener?.cancel(); pairListener = nil; pairBrowser?.cancel(); pairBrowser = nil }

    private func stopAll() {
        stopPairing()
        if let e = exchange { exchange = nil; e.onDone = nil; e.cancel() }
        share?.stop(); share = nil
        show?.stop(); show = nil
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
    }

    // MARK: Running

    private func startSharing() {
        stopAll()
        guard let p = Store.load(.share) else { pair(.share); return }
        defaults.set(Role.share.rawValue, forKey: "role")
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            page("Allow screen recording", "LendScreen sends the extra screen’s picture to \(p.peer). Turn on LendScreen in System Settings > Privacy & Security > Screen Recording, then quit and reopen it.", [
                ("Open System Settings", { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }),
                ("Quit LendScreen", { NSApp.terminate(nil) }),
            ])
            return
        }
        let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength), m = NSMenu()
        i.button?.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "LendScreen")
        statusLine = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
        m.addItem(statusLine); m.addItem(.separator())
        for (t, a, k) in [("Arrange Displays…", #selector(arrange), ""), ("Stop Sharing", #selector(stopSharing), ""), ("Quit LendScreen", #selector(quit), "q")] {
            let x = NSMenuItem(title: t, action: a, keyEquivalent: k); x.target = self; m.addItem(x)
        }
        i.menu = m; item = i
        let s = ShareService(p); share = s
        s.onStatus = { [weak self] t in self?.statusLine.title = t }
        s.start()
        window.orderOut(nil); NSApp.setActivationPolicy(.accessory)
    }

    private func startShowing() {
        stopAll()
        guard let p = Store.load(.show) else { pair(.show); return }
        defaults.set(Role.show.rawValue, forKey: "role")
        page("Connecting to \(p.peer)…", "Make sure LendScreen is running there. While connected, press Esc to stop.", [("Cancel", { [weak self] in self?.home() })])
        let s = ShowService(p); show = s
        s.onStop = { [weak self] in self?.show = nil; self?.home() }
        s.start()
    }

    @objc private func arrange() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!) }
    @objc private func stopSharing() { home() }
    @objc private func quit() { NSApp.terminate(nil) }
}

@main struct Main {
    static func main() {
        #if TESTING
        if runTests() { return }
        #endif
        let app = NSApplication.shared, d = AppDelegate()
        app.delegate = d
        app.setActivationPolicy(.regular)
        withExtendedLifetime(d) { app.run() }
    }
}

import AppKit
import AVFoundation
import Network

private final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }

/// Finds the paired Mac and shows its extra display full-screen. Main thread.
final class ShowService {
    private let pairing: Pairing
    private let layer = AVSampleBufferDisplayLayer()
    private let label = NSTextField(labelWithString: "Reconnecting…\nPress Esc to stop")
    private var window: NSWindow?, browser: NWBrowser?, conn: NWConnection?, endpoint: NWEndpoint?
    private var format: CMVideoFormatDescription?, last = Date(), timer: Timer?, activity: NSObjectProtocol?
    private var monitor: Any?, observer: Any?, stopped = false
    var onStop: (() -> Void)?
    #if TESTING
    var onSample: ((CMSampleBuffer, CMVideoFormatDescription, UInt64) -> Void)?
    var fakeScreen: ScreenSize?
    #endif

    init(_ p: Pairing) { pairing = p }

    func start() {
        browse()
        timer = .scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.conn == nil { self.connect() } else if Date().timeIntervalSince(self.last) > 6 { self.drop() }
        }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, let w = self.window, let f = NSScreen.main?.frame, f != w.frame else { return }
            w.setFrame(f, display: true); self.drop()    // reconnect to ask for the new size
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        timer?.invalidate(); browser?.cancel(); drop()
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        window?.orderOut(nil); window = nil
        NSApp.presentationOptions = []
    }

    private func screenSize() -> ScreenSize? {
        #if TESTING
        if let fakeScreen { return fakeScreen }
        #endif
        guard let s = NSScreen.main else { return nil }
        return ScreenSize(width: Int(s.frame.width), height: Int(s.frame.height), scale: s.backingScaleFactor >= 2 ? 2 : 1)
    }

    private func openWindow() {
        guard window == nil, let screen = NSScreen.main else { return }
        let w = KeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        v.wantsLayer = true
        v.layer?.backgroundColor = .black
        layer.frame = v.bounds; layer.videoGravity = .resizeAspect
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        v.layer?.addSublayer(layer)
        label.textColor = .white; label.alignment = .center; label.font = .systemFont(ofSize: 24)
        label.maximumNumberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: v.centerXAnchor),
                                     label.centerYAnchor.constraint(equalTo: v.centerYAnchor)])
        w.contentView = v; w.backgroundColor = .black
        w.makeKeyAndOrderFront(nil); window = w
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
        NSApp.activate(ignoringOtherApps: true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53 { self?.stop(); self?.onStop?(); return nil }
            return e.modifierFlags.contains(.command) ? e : nil    // keep Cmd-H and Cmd-Q working
        }
    }

    private func browse() {
        let b = NWBrowser(for: .bonjour(type: displayService, domain: nil), using: NWParameters())
        b.browseResultsChangedHandler = { [weak self] r, _ in
            guard let self else { return }
            self.endpoint = r.map(\.endpoint).first {
                if case .service(let n, _, _, _) = $0 { return n.hasPrefix("LendScreen \(self.pairing.id)") }
                return false
            }
            if self.conn == nil { self.connect() }
        }
        b.stateUpdateHandler = { [weak self] s in
            guard case .failed = s, let self, !self.stopped else { return }
            self.browser?.cancel()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if !self.stopped { self.browse() } }
        }
        b.start(queue: .main); browser = b
    }

    private func connect() {
        guard !stopped, conn == nil, let endpoint, let z = screenSize() else { return }
        let c = NWConnection(to: endpoint, using: secureParameters(pairing))
        conn = c; last = Date()
        c.stateUpdateHandler = { [weak self, weak c] s in
            guard let self, let c, self.conn === c else { return }
            switch s {
            case .ready:
                self.last = Date()
                c.send(content: packet(.hello, Data(be32: z.width) + Data(be32: z.height) + Data(be32: z.scale)), completion: .idempotent)
                readPackets(c, limit: 16_000_000, { t, b in
                    guard self.conn === c else { return false }
                    self.last = Date()
                    if t == .format { self.setFormat(b) } else if t == .frame { self.show(b) }
                    return self.conn === c
                }, ended: { if self.conn === c { self.drop() } })
            case .failed: self.drop()
            default: break
            }
        }
        c.start(queue: .main)
    }

    private func drop() {
        conn?.stateUpdateHandler = nil; conn?.cancel(); conn = nil; format = nil
        layer.flushAndRemoveImage()
        label.isHidden = false
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil; NSCursor.unhide() }
    }

    private func setFormat(_ b: Data) {
        var sets: [[UInt8]] = [], i = 0
        while i + 4 <= b.count {
            let n = b.be32(i); i += 4
            guard n > 0, i + n <= b.count else { drop(); return }
            sets.append([UInt8](b[(b.startIndex + i)..<(b.startIndex + i + n)])); i += n
        }
        guard sets.count >= 2 else { drop(); return }
        let ptrs = sets.map { s -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: s.count); p.initialize(from: s, count: s.count); return p }
        defer { ptrs.forEach { $0.deallocate() } }
        CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count,
            parameterSetPointers: ptrs.map { UnsafePointer($0) }, parameterSetSizes: sets.map(\.count),
            nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        #if TESTING
        if onSample != nil { return }
        #endif
        openWindow()
        label.isHidden = true
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Showing the MacBook display")
            NSCursor.hide()
        }
    }

    private func show(_ b: Data) {
        guard b.count > 8, let format else { return }
        let stamp = b.be64(0), n = b.count - 8
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: n, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let block else { return }
        _ = b.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress! + 8, blockBuffer: block, offsetIntoDestination: 0, dataLength: n) }
        var sb: CMSampleBuffer?, size = n
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(stamp), timescale: 1_000_000_000), decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sb) == noErr, let sb else { return }
        #if TESTING
        if let onSample { onSample(sb, format, stamp); return }
        #endif
        if let a = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(a, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        // A failed decoder needs a fresh key frame; reconnecting gets one.
        if layer.status == .failed || layer.requiresFlushToResumeDecoding { drop(); return }
        layer.enqueue(sb)
    }
}

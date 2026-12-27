// Compiled only by test.sh with -D TESTING; never part of a release.
import AppKit
import Network
import VideoToolbox

private func out(_ s: String) { print(s); fflush(stdout) }
private var keep: [Any] = []

func runTests() -> Bool {
    let a = CommandLine.arguments
    guard a.count > 1 else { return false }
    switch a[1] {
    case "math": math()
    case "pair-share", "pair-show": pair(a[1] == "pair-share" ? .share : .show)
    case "share": share()
    case "show": show(ScreenSize(width: Int(a[2])!, height: Int(a[3])!, scale: Int(a[4])!)!)
    case "display": display(ScreenSize(width: Int(a[2])!, height: Int(a[3])!, scale: Int(a[4])!)!)
    case "ui": ui(a[2])
    default: return false
    }
    return true
}

/// Saves a picture of the first window.
private func ui(_ path: String) {
    let app = NSApplication.shared, d = AppDelegate(); app.delegate = d; keep.append(d)
    app.setActivationPolicy(.regular)
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        let v = app.windows.first { $0.title == "LendScreen" }!.contentView!
        let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
        v.cacheDisplay(in: v.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path)); exit(0)
    }
    app.run()
}

private func math() {
    let s = PairingMath(), r = PairingMath(), evil = PairingMath()
    let a = try! s.finish(share: s.half, show: r.half, peer: r.half), b = try! r.finish(share: s.half, show: r.half, peer: s.half)
    precondition(a.code == b.code && a.key == b.key && a.id == b.id, "both sides agree")
    let m1 = try! s.finish(share: s.half, show: evil.half, peer: evil.half), m2 = try! r.finish(share: evil.half, show: r.half, peer: evil.half)
    precondition(m1.key != m2.key && m1.code != m2.code, "a middleman gives different codes")
    precondition(PairingMath.commitment(s.half) != PairingMath.commitment(evil.half), "commitment binds")
    precondition(PairingMath.proof(a.key, .share) != PairingMath.proof(a.key, .show), "proofs cannot be reflected")
    precondition(ScreenSize(width: 99999, height: 1, scale: 1) == nil && ScreenSize(width: 1920, height: 1080, scale: 0) == nil, "size limits")
    let v = ScreenSize(width: 2560, height: 1440, scale: 2)!.video
    precondition(v.w == 3840 && v.h == 2160, "5K is scaled down, got \(v)")
    out("math ok")
}

private func pair(_ r: Role) {
    let tamper = ProcessInfo.processInfo.environment["REJECT"] != nil
    func go(_ c: NWConnection) {
        let e = PairingExchange(c, r); keep.append(e)
        e.onCode = { code, _ in out("\(r.rawValue) code \(code)"); tamper ? e.cancel() : e.confirm() }
        e.onDone = { p in
            if let p { try! Store.save(p, r) }
            out("\(r.rawValue) paired \(p != nil)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { exit(p == nil ? 1 : 0) }
        }
        e.start()
    }
    let p = NWParameters(tls: nil, tcp: tcpOptions())
    if r == .share {
        let l = try! NWListener(using: p); l.service = .init(name: "LendScreen test", type: pairingService)
        l.newConnectionHandler = go; l.start(queue: .main); keep.append(l)
    } else {
        let b = NWBrowser(for: .bonjour(type: pairingService, domain: nil), using: NWParameters()); var used = false
        b.browseResultsChangedHandler = { x, _ in if let f = x.first, !used { used = true; go(NWConnection(to: f.endpoint, using: p)) } }
        b.start(queue: .main); keep.append(b)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { out("timeout"); exit(2) }
    dispatchMain()
}

private func share() {
    let s = ShareService(Store.load(.share)!); keep.append(s)
    s.onStatus = { out("share: " + $0) }
    s.pattern = { session, z in
        let (w, h) = z.video, q = DispatchQueue(label: "pattern")
        out("asked for \(z.width)x\(z.height)@\(z.scale), sending \(w)x\(h)")
        let t = DispatchSource.makeTimerSource(queue: q); var n = 0
        t.schedule(deadline: .now(), repeating: 1.0 / 60)
        t.setEventHandler { [weak session] in
            guard let session else { t.cancel(); return }
            var px: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &px)
            guard let px else { return }
            CVPixelBufferLockBaseAddress(px, [])
            memset(CVPixelBufferGetBaseAddress(px)!, Int32(n % 200), CVPixelBufferGetDataSize(px))
            CVPixelBufferUnlockBaseAddress(px, []); n += 1
            session.submitFromTest(px)
        }
        t.resume(); keep.append(t)
    }
    s.start(); dispatchMain()
}

private func show(_ z: ScreenSize) {
    let s = ShowService(Store.load(.show)!); keep.append(s)
    var dec: VTDecompressionSession?, lat: [Double] = [], dims = "", errors = 0; let lock = NSLock()
    s.fakeScreen = z
    s.onSample = { sb, f, stamp in
        if dec == nil {
            VTDecompressionSessionCreate(allocator: nil, formatDescription: f, decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &dec)
            let d = CMVideoFormatDescriptionGetDimensions(f); dims = "\(d.width)x\(d.height)"
        }
        guard let dec else { return }
        VTDecompressionSessionDecodeFrame(dec, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { st, _, img, _, _ in
            lock.lock(); defer { lock.unlock() }
            if st == noErr, img != nil { lat.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - stamp) / 1e6) } else { errors += 1 }
        }
    }
    s.start()
    Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { _ in
        lock.lock(); let l = lat.sorted()
        out("show: \(l.count) frames \(dims) errors \(errors)" + (l.isEmpty ? "" : String(format: " median %.1f ms", l[l.count / 2])))
        exit(l.isEmpty || errors > 0 ? 1 : 0)
    }
    RunLoop.main.run()
}

private func display(_ z: ScreenSize) {
    func list(_ s: String) { out(s + " " + ExtraDisplay.online().map { d in
        "\(d):\(CGDisplayBounds(d)) px \(CGDisplayCopyDisplayMode(d)?.pixelWidth ?? 0) mirrors \(CGDisplayMirrorsDisplay(d))" }.joined(separator: " | ")) }
    let d = ExtraDisplay()
    list("before"); out("created \(d.create(z))")
    RunLoop.main.run(until: Date() + 3); list("during")
    d.remove(); out("removed, freed \(d.isFreed)"); RunLoop.main.run(until: Date() + 6); list("after")
}

import AppKit
import Network
import ScreenCaptureKit
import VideoToolbox

// MARK: Virtual display

/// The screen the other Mac asked for, in points, plus its Retina scale.
struct ScreenSize: Equatable {
    var width: Int, height: Int, scale: Int
    init?(width: Int, height: Int, scale: Int) {
        guard (640...3840).contains(width), (480...2400).contains(height), (1...2).contains(scale) else { return nil }
        self.width = width & ~1; self.height = height & ~1; self.scale = scale
    }
    /// Pixels sent over the network, capped at 4K: the low-latency H.264 encoder
    /// silently drops every frame at 4096x2304.
    var video: (w: Int, h: Int) {
        let w = Double(width * scale), h = Double(height * scale), f = min(1, 3840 / w, 2160 / h)
        return (Int(w * f) & ~1, Int(h * f) & ~1)
    }
}

final class ExtraDisplay {
    private var display: CGVirtualDisplay?
    private(set) var size: ScreenSize?
    #if TESTING
    private weak var probe: CGVirtualDisplay?
    var isFreed: Bool { probe == nil }
    #endif
    var id: CGDirectDisplayID { display?.displayID ?? 0 }

    static func online() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return Array(ids.prefix(Int(n)))
    }

    // The pool releases temporary references, so remove() really detaches the display.
    func create(_ z: ScreenSize) -> Bool { autoreleasepool { makeDisplay(z) } }

    private func makeDisplay(_ z: ScreenSize) -> Bool {
        let before = Self.online().map { ($0, CGDisplayBounds($0), CGDisplayMirrorsDisplay($0)) }
        let d = CGVirtualDisplayDescriptor()
        d.queue = .main; d.name = "LendScreen"
        d.maxPixelsWide = UInt32(z.width * z.scale); d.maxPixelsHigh = UInt32(z.height * z.scale)
        d.sizeInMillimeters = CGSize(width: Double(z.width) * 0.248, height: Double(z.height) * 0.248)
        d.vendorID = 0x1AC; d.productID = 0x4C53; d.serialNum = UInt32(z.width * 10 + z.scale)
        guard let v = CGVirtualDisplay(descriptor: d) else { return false }
        let s = CGVirtualDisplaySettings()
        s.hiDPI = z.scale == 2 ? 1 : 0
        s.modes = [CGVirtualDisplayMode(width: UInt32(z.width), height: UInt32(z.height), refreshRate: 60) as Any]
        guard v.apply(s) else { return false }
        display = v; size = z
        #if TESTING
        probe = v
        #endif
        // Let macOS finish attaching it, then undo mirroring if macOS chose that.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.display === v else { return }
            self.extendIfMirrored(before, z)
        }
        return true
    }

    private func extendIfMirrored(_ before: [(CGDirectDisplayID, CGRect, CGDirectDisplayID)], _ z: ScreenSize) {
        let vid = id
        let mirrored = Self.online().filter {
            CGDisplayMirrorsDisplay($0) == vid || ($0 == vid && CGDisplayMirrorsDisplay($0) != 0)
        }
        guard !mirrored.isEmpty else { return }
        var c: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&c) == .success else { return }
        for m in mirrored { CGConfigureDisplayMirrorOfDisplay(c, m, kCGNullDirectDisplay) }
        for (d, r, m) in before where m == 0 {
            CGConfigureDisplayOrigin(c, d, Int32(r.minX), Int32(r.minY))
        }
        let x = before.map(\.1).filter { $0.maxY > 0 && $0.minY < CGFloat(z.height) }.map(\.maxX).max() ?? 0
        CGConfigureDisplayOrigin(c, vid, Int32(x), 0)
        let r = CGCompleteDisplayConfiguration(c, .permanently)
        if r != .success { NSLog("LendScreen: could not extend display (%d)", r.rawValue) }
    }

    func remove() { autoreleasepool { display = nil; size = nil } }
}

// MARK: Encoder + connection for one viewer

final class Session: NSObject, SCStreamOutput, SCStreamDelegate {
    let conn: NWConnection
    private let q: DispatchQueue
    private var W = 0, H = 0
    private var encoder: VTCompressionSession?
    private var stream: SCStream?
    private var timer: DispatchSourceTimer?
    private var inFlight = 0
    private var waiting: CVPixelBuffer?      // newest frame held back while the network is busy
    private var sentFormat = false
    private var ended = false
    var onEnd: ((String) -> Void)?

    init(_ c: NWConnection, _ q: DispatchQueue) { conn = c; self.q = q }

    func startEncoder(_ z: ScreenSize) -> Bool {
        (W, H) = z.video
        let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(W), height: Int32(H),
            codecType: kCMVideoCodecType_H264, encoderSpecification: spec, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &encoder) == noErr, let e = encoder else { return false }
        for (k, v) in [
            (kVTCompressionPropertyKey_RealTime, true as CFTypeRef),
            (kVTCompressionPropertyKey_AllowFrameReordering, false as CFTypeRef),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel),
            (kVTCompressionPropertyKey_AverageBitRate, min(60_000_000, W * H * 12) as CFTypeRef),
            (kVTCompressionPropertyKey_ExpectedFrameRate, 60 as CFTypeRef),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, 3600 as CFTypeRef),
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] { VTSessionSetProperty(e, key: k, value: v) }
        VTCompressionSessionPrepareToEncodeFrames(e)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.conn.send(content: packet(.ping), completion: .idempotent) }
        t.resume(); timer = t
        return true
    }

    func capture(_ id: CGDirectDisplayID) async throws {
        var target: SCDisplay?
        for _ in 0..<20 {
            target = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                .displays.first { $0.displayID == id }
            if target != nil { break }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        guard let target else { throw NSError(domain: "LendScreen", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "The virtual display did not appear"]) }
        let c = SCStreamConfiguration()
        c.width = W; c.height = H
        c.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.colorSpaceName = CGColorSpace.itur_709
        c.queueDepth = 6
        c.showsCursor = true
        let s = SCStream(filter: SCContentFilter(display: target, excludingWindows: []), configuration: c, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        try await s.startCapture()
        q.async { if self.ended { s.stopCapture { _ in } } else { self.stream = s } }
    }

    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let a = CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = a.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let px = b.imageBuffer else { return }
        submit(px)
    }

    func stream(_ s: SCStream, didStopWithError e: Error) { q.async { self.end("Capture stopped: \(e.localizedDescription)") } }

    #if TESTING
    func submitFromTest(_ px: CVPixelBuffer) { q.async { self.submit(px) } }
    #endif

    /// Runs on q. Skips frames before encoding when the network lags, but always sends the newest one.
    func submit(_ px: CVPixelBuffer) {
        guard !ended, let e = encoder else { return }
        if inFlight >= 3 { waiting = px; return }
        waiting = nil
        inFlight += 1
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let r = VTCompressionSessionEncodeFrame(e, imageBuffer: px,
            presentationTimeStamp: CMTime(value: Int64(now), timescale: 1_000_000_000),
            duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { [weak self] st, _, sb in
            self?.q.async { self?.send(st, sb, now) }
        }
        if r != noErr { finishedOne() }
    }

    private func finishedOne() {
        inFlight -= 1
        if let w = waiting { submit(w) }
    }

    private func send(_ st: OSStatus, _ sb: CMSampleBuffer?, _ stamp: UInt64) {
        guard !ended else { return }
        guard st == noErr, let sb, let block = sb.dataBuffer, let f = sb.formatDescription else { finishedOne(); return }
        var out = Data()
        if !sentFormat {
            var body = Data(), n = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &n, nalUnitHeaderLengthOut: nil)
            for i in 0..<n {
                var p: UnsafePointer<UInt8>?, size = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: i, parameterSetPointerOut: &p,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                guard let p else { continue }
                var be = UInt32(size).bigEndian
                body.append(Data(bytes: &be, count: 4)); body.append(p, count: size)
            }
            out.append(packet(.format, body)); sentFormat = true
        }
        var be = stamp.bigEndian
        var body = Data(bytes: &be, count: 8)
        guard let bytes = try? block.dataBytes() else { finishedOne(); return }
        body.append(bytes)
        out.append(packet(.frame, body))
        conn.send(content: out, completion: .contentProcessed { [weak self] err in
            guard let self, !self.ended else { return }
            if let err { self.end("Connection lost: \(err.localizedDescription)") } else { self.finishedOne() }
        })
    }

    /// Runs on q.
    func end(_ why: String) {
        guard !ended else { return }
        ended = true
        timer?.cancel(); waiting = nil
        stream?.stopCapture { _ in }; stream = nil
        if let e = encoder { VTCompressionSessionInvalidate(e) }
        encoder = nil
        conn.stateUpdateHandler = nil; conn.cancel()
        onEnd?(why)
    }
}

// MARK: Sharing service

/// Waits for the paired Mac, then gives it an extra display. Main thread.
final class ShareService {
    private let pairing: Pairing
    private let q = DispatchQueue(label: "stream", qos: .userInteractive)
    private let display = ExtraDisplay()
    private var listener: NWListener?, session: Session?, removal: DispatchWorkItem?, stopped = false
    var onStatus: ((String) -> Void)?
    #if TESTING
    var pattern: ((Session, ScreenSize) -> Void)?
    #endif

    init(_ p: Pairing) { pairing = p }

    func start() {
        guard !stopped else { return }
        do {
            let l = try NWListener(using: secureParameters(pairing))
            l.service = .init(name: "LendScreen \(pairing.id)", type: displayService)
            l.stateUpdateHandler = { [weak self] s in
                switch s {
                case .ready: self?.onStatus?("Waiting for \(self?.pairing.peer ?? "")")
                case .failed(let e): self?.retry(e)
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.start(queue: .main); listener = l
        } catch { retry(error) }
    }

    private func retry(_ e: Error) {
        onStatus?("Network problem, retrying: \(e.localizedDescription)")
        listener?.cancel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.start() }
    }

    func stop() {
        stopped = true
        listener?.cancel(); removal?.cancel()
        if let s = session { session = nil; q.async { s.end("Stopped") } }
        display.remove()
    }

    private func accept(_ c: NWConnection) {
        let s = Session(c, q)
        c.stateUpdateHandler = { [s] st in if case .failed(let e) = st { s.end(e.localizedDescription) } }
        c.start(queue: q)
        // Messages arrive only after the TLS handshake, so an unpaired device cannot get this far.
        var greeted = false
        readPackets(c, limit: 64, { [weak self] t, b in
            guard t == .hello, !greeted, b.count == 12,
                  let z = ScreenSize(width: b.be32(0), height: b.be32(4), scale: b.be32(8)) else { s.end("Unexpected message"); return false }
            greeted = true
            DispatchQueue.main.async { self?.begin(s, z) }
            return true
        }, ended: { s.end("disconnected") })
    }

    private func begin(_ s: Session, _ z: ScreenSize) {
        guard !stopped else { q.async { s.end("Stopped") }; return }
        if let old = session { session = nil; q.async { old.end("Replaced") } }
        session = s
        removal?.cancel()
        s.onEnd = { [weak self, weak s] why in DispatchQueue.main.async {
            guard let self, let s, self.session === s else { return }
            self.session = nil
            self.onStatus?("Waiting for \(self.pairing.peer) (\(why))")
            // Keep the display briefly so a Wi-Fi blip does not shuffle windows.
            let w = DispatchWorkItem { [weak self] in self?.display.remove() }
            self.removal = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: w)
        } }
        q.async {
            guard s.startEncoder(z) else { s.end("Video encoder unavailable"); return }
            DispatchQueue.main.async { self.startVideo(s, z) }
        }
    }

    private func startVideo(_ s: Session, _ z: ScreenSize) {
        guard session === s else { return }
        #if TESTING
        if let pattern { pattern(s, z); onStatus?("Connected"); return }
        #endif
        if display.size != z {
            display.remove()
            guard display.create(z) else { q.async { s.end("macOS refused the extra display") }; return }
        }
        let id = display.id
        Task {
            do { try await s.capture(id); await MainActor.run { if self.session === s { self.onStatus?("Connected to \(self.pairing.peer)") } } }
            catch { self.q.async { s.end(error.localizedDescription) } }
        }
    }
}

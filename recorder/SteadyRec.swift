// steadyrecd: background screen recorder. Screen (ScreenCaptureKit, hardware HEVC) + system audio (SCK) +
// microphone (Core Audio HAL, follows the input device actually in use) written on one host-clock timeline.
import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import IOKit
import ScreenCaptureKit

// MARK: - Config and status

struct Request: Codable { var out: String; var active: Bool; var fps: Int?; var maxWidth: Int?; var videoBitrate: Int?; var ignore: [String]? }

let runDir: URL = {
    if let d = ProcessInfo.processInfo.environment["STEADYREC_RUN_DIR"] { return URL(fileURLWithPath: d) }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/steadyrec")
}()
let sampleRate = 48000.0
let logQueue = DispatchQueue(label: "steadyrec.log")
var eventsHandle: FileHandle?

func now() -> String { ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime, .withFractionalSeconds]) }

func event(_ kind: String, _ fields: [String: Any] = [:]) {
    var d = fields; d["t"] = now(); d["event"] = kind; d["rel"] = Timeline.shared.rel()
    guard let data = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]) else { return }
    logQueue.async { eventsHandle?.write(data + Data("\n".utf8)) }
}

// MARK: - Host clock timeline

final class Timeline {
    static let shared = Timeline()
    private(set) var t0: CMTime = .invalid
    private(set) var t0Epoch = 0.0
    func start() { t0 = CMClockGetTime(CMClockGetHostTimeClock()); t0Epoch = Date().timeIntervalSince1970 }
    func rel(_ host: CMTime) -> Double { t0.isValid ? CMTimeGetSeconds(CMTimeSubtract(host, t0)) : 0 }
    func rel() -> Double { rel(CMClockGetTime(CMClockGetHostTimeClock())) }
    func relHostTicks(_ ticks: UInt64) -> Double { rel(CMClockMakeHostTimeFromSystemUnits(ticks)) }
}

// MARK: - Writer

final class Writer {
    let q = DispatchQueue(label: "steadyrec.writer", qos: .userInitiated)
    let asset: AVAssetWriter
    let vIn: AVAssetWriterInput
    let micIn: AVAssetWriterInput
    let sysIn: AVAssetWriterInput
    let micTrack: AudioTrack
    let sysTrack: AudioTrack
    var lastPixel: CVPixelBuffer?
    var lastVideoRel = -1.0
    var videoFrames = 0
    var failed = false
    let width: Int, height: Int, fps: Int

    init(url: URL, width: Int, height: Int, fps: Int, bitrate: Int) throws {
        self.width = width; self.height = height; self.fps = fps
        asset = try AVAssetWriter(outputURL: url, fileType: .mov)
        asset.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate, AVVideoExpectedSourceFrameRateKey: fps,
                                              AVVideoMaxKeyFrameIntervalDurationKey: 2, AVVideoAllowFrameReorderingKey: false]])
        func aac(_ ch: Int, _ br: Int) -> [String: Any] {
            [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: ch, AVEncoderBitRateKey: br]
        }
        micIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aac(1, 96000))
        sysIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aac(2, 160000))
        for i in [vIn, micIn, sysIn] { i.expectsMediaDataInRealTime = true; asset.add(i) }
        micIn.metadata = [Writer.title("mic")]; sysIn.metadata = [Writer.title("system")]
        micTrack = AudioTrack(name: "mic", channels: 1)
        sysTrack = AudioTrack(name: "system", channels: 2)
        micTrack.writer = self; sysTrack.writer = self
        guard asset.startWriting() else { throw asset.error ?? NSError(domain: "steadyrec", code: 1) }
        asset.startSession(atSourceTime: .zero)
    }

    static func title(_ s: String) -> AVMetadataItem {
        let m = AVMutableMetadataItem(); m.identifier = .quickTimeUserDataTrackName; m.value = s as NSString; return m
    }

    func appendVideo(_ pb: CVPixelBuffer, rel: Double) {
        q.async { [self] in
            guard !failed, rel > lastVideoRel + 0.001 else { return }
            lastPixel = pb
            guard vIn.isReadyForMoreMediaData else { return }
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: rel, preferredTimescale: 90000), decodeTimeStamp: .invalid)
            var fmt: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fmt)
            var sb: CMSampleBuffer?
            guard let fmt, CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sb) == noErr, let sb else { return }
            if vIn.append(sb) { lastVideoRel = rel; videoFrames += 1 } else { fail("video append") }
        }
    }

    // Keeps the video track alive when the screen is static or unavailable (repeat last frame / black).
    func heartbeatVideo() {
        q.async { [self] in
            let r = Timeline.shared.rel()
            guard r - lastVideoRel > 0.5 else { return }
            let pb = lastPixel ?? Writer.black(width, height)
            if let pb { lastPixel = pb; q.async { self.appendVideo(pb, rel: r) } }
        }
    }

    static func black(_ w: Int, _ h: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        if let pb { CVPixelBufferLockBaseAddress(pb, []); memset(CVPixelBufferGetBaseAddress(pb), 0, CVPixelBufferGetDataSize(pb)); CVPixelBufferUnlockBaseAddress(pb, []) }
        return pb
    }

    func fail(_ what: String) {
        guard !failed else { return }
        failed = true
        event("writer_failed", ["what": what, "error": asset.error?.localizedDescription ?? "?"])
    }

    func finish(_ done: @escaping () -> Void) {
        let end = Timeline.shared.rel()
        micTrack.padTo(end); sysTrack.padTo(end)
        heartbeatVideo()
        q.async { [self] in
            if let pb = lastPixel, end > lastVideoRel + 0.001, vIn.isReadyForMoreMediaData {
                var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: end, preferredTimescale: 90000), decodeTimeStamp: .invalid)
                var fmt: CMVideoFormatDescription?; var sb: CMSampleBuffer?
                CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fmt)
                if let fmt, CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sb) == noErr, let sb { vIn.append(sb) }
            }
            vIn.markAsFinished()
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline { let a = micTrack.drain(force: true), b = sysTrack.drain(force: true); if a && b { break }; usleep(5000) }
            micIn.markAsFinished(); sysIn.markAsFinished()
            asset.endSession(atSourceTime: CMTime(seconds: end, preferredTimescale: 48000))
            asset.finishWriting { done() }
        }
    }
}

// One audio track on the shared timeline: gaps become silence, overlaps are trimmed, so tracks never drift apart.
final class AudioTrack {
    let name: String, channels: Int
    weak var writer: Writer?
    var written: Int64 = 0            // frames already placed on the timeline
    var pending: [Float] = []         // interleaved frames waiting for the encoder
    var pendingStart: Int64 = 0
    var gapFrames: Int64 = 0, gapCount = 0, droppedFrames: Int64 = 0
    var peakWindow: Float = 0, nonZeroFrames: Int64 = 0, loudFrames: Int64 = 0
    let lock = NSLock()
    init(name: String, channels: Int) { self.name = name; self.channels = channels }

    // samples: interleaved Float32 at 48 kHz; rel: timeline seconds of the first frame.
    func push(_ samples: [Float], rel: Double) {
        let frames = Int64(samples.count / channels)
        guard frames > 0 else { return }
        lock.lock()
        let expected = Int64((rel * sampleRate).rounded())
        var s = samples[...]
        let ahead = expected - written
        if ahead > Int64(sampleRate * 0.08) {
            pending.append(contentsOf: [Float](repeating: 0, count: Int(ahead) * channels))
            gapFrames += ahead; gapCount += 1; written += ahead
            if ahead > Int64(sampleRate * 0.25) { let a = ahead; DispatchQueue.global().async { event("gap", ["track": self.name, "ms": Int(Double(a) / sampleRate * 1000)]) } }
        } else if ahead < -Int64(sampleRate * 0.08) {
            let drop = min(Int(-ahead), Int(frames))
            s = s.dropFirst(drop * channels); droppedFrames += Int64(drop)
        }
        for v in s { let a = abs(v); if a > peakWindow { peakWindow = a }; if a > 1e-6 { nonZeroFrames += 1 }; if a > 0.003 { loudFrames += 1 } }
        pending.append(contentsOf: s); written += Int64(s.count / channels)
        lock.unlock()
        writer?.q.async { self.drain(force: false) }
    }

    func padTo(_ rel: Double) {
        lock.lock()
        let target = Int64(rel * sampleRate)
        if target > written { pending.append(contentsOf: [Float](repeating: 0, count: Int(target - written) * channels)); written = target }
        lock.unlock()
    }

    func takePeak() -> Float { lock.lock(); defer { peakWindow = 0; lock.unlock() }; return peakWindow }

    // Called on writer queue; hands ~100 ms chunks to the encoder, keeps data if the encoder is busy.
    // Returns true when nothing is left pending; with force it never waits, the caller round-robins.
    @discardableResult
    func drain(force: Bool) -> Bool {
        guard let w = writer, !w.failed else { return true }
        let input = name == "mic" ? w.micIn : w.sysIn
        while true {
            lock.lock()
            let avail = pending.count / channels
            let chunk = 4800
            if avail == 0 || (!force && avail < chunk) { lock.unlock(); return avail == 0 }
            if !input.isReadyForMoreMediaData {
                lock.unlock()
                if force { return false }
                w.q.asyncAfter(deadline: .now() + 0.05) { self.drain(force: false) }
                return false
            }
            let n = min(avail, chunk * 4)
            let data = Array(pending[0..<(n * channels)])
            pending.removeFirst(n * channels)
            let start = pendingStart; pendingStart += Int64(n)
            lock.unlock()
            if let sb = AudioTrack.makeBuffer(data, frames: n, channels: channels, start: start), !input.append(sb) { w.fail("\(name) append") }
        }
    }

    static func makeBuffer(_ data: [Float], frames: Int, channels: Int, start: Int64) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: UInt32(4 * channels),
            mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels), mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var fmt: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt) == noErr, let fmt else { return nil }
        let bytes = data.count * 4
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return nil }
        data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) }
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: fmt, sampleCount: frames,
            presentationTimeStamp: CMTime(value: start, timescale: CMTimeScale(sampleRate)), packetDescriptions: nil, sampleBufferOut: &sb)
        return sb
    }
}

// MARK: - Core Audio helpers

enum CA {
    static func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func u32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var a = addr(sel, scope); var v: UInt32 = 0; var sz = UInt32(4)
        return AudioObjectGetPropertyData(obj, &a, 0, nil, &sz, &v) == noErr ? v : nil
    }
    static func f64(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> Double? {
        var a = addr(sel); var v: Double = 0; var sz = UInt32(8)
        return AudioObjectGetPropertyData(obj, &a, 0, nil, &sz, &v) == noErr ? v : nil
    }
    static func str(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = addr(sel); var v: Unmanaged<CFString>?; var sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &sz, &v) == noErr, let v else { return nil }
        return v.takeRetainedValue() as String
    }
    static func ids(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = addr(sel, scope); var sz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &sz) == noErr, sz > 0 else { return [] }
        var arr = [AudioObjectID](repeating: 0, count: Int(sz) / 4)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &sz, &arr) == noErr else { return [] }
        return arr
    }
    static func inputChannels(_ dev: AudioObjectID) -> Int {
        var a = addr(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput); var sz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &sz) == noErr, sz > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(sz), alignment: 16); defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &sz, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

struct InputDevice: CustomStringConvertible {
    let id: AudioObjectID; let name: String; let uid: String; let transport: UInt32; let rate: Double
    var builtIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }
    var virtual: Bool { transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate || transport == kAudioDeviceTransportTypeUnknown }
    var kind: String {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "builtin"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "bluetooth"
        case kAudioDeviceTransportTypeUSB: return "usb"
        default: return virtual ? "virtual" : "other"
        }
    }
    var description: String { "\(name) [\(kind) \(Int(rate)) Hz]" }
    var rank: Int { switch kind { case "bluetooth": return 0; case "usb": return 1; case "other": return 2; case "builtin": return 3; default: return 4 } }
}

// Test hook: STEADYREC_FAKE_TRANSPORT="BlackHole 2ch=bluetooth,BlackHole 16ch=usb" lets virtual loopbacks stand in for real mics.
let fakeTransport: [String: UInt32] = {
    var m: [String: UInt32] = [:]
    let kinds: [String: UInt32] = ["bluetooth": kAudioDeviceTransportTypeBluetooth, "usb": kAudioDeviceTransportTypeUSB, "builtin": kAudioDeviceTransportTypeBuiltIn]
    for kv in (ProcessInfo.processInfo.environment["STEADYREC_FAKE_TRANSPORT"] ?? "").split(separator: ",") {
        let p = kv.split(separator: "=", maxSplits: 1).map(String.init)
        if p.count == 2, let k = kinds[p[1]] { m[p[0]] = k }
    }
    return m
}()

func listInputs() -> [InputDevice] {
    CA.ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).compactMap { d in
        guard CA.inputChannels(d) > 0, CA.u32(d, kAudioDevicePropertyDeviceIsAlive) ?? 0 == 1 else { return nil }
        let name = CA.str(d, kAudioObjectPropertyName) ?? "?"
        return InputDevice(id: d, name: name, uid: CA.str(d, kAudioDevicePropertyDeviceUID) ?? "?",
                           transport: fakeTransport[name] ?? CA.u32(d, kAudioDevicePropertyTransportType) ?? 0, rate: CA.f64(d, kAudioDevicePropertyNominalSampleRate) ?? 0)
    }
}

// Input devices other apps (meeting apps) are actively recording from, ignoring background listeners.
func devicesInUseByOthers(ignore: [String]) -> Set<AudioObjectID> {
    var out = Set<AudioObjectID>()
    let me = getpid()
    for p in CA.ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
        guard CA.u32(p, kAudioProcessPropertyIsRunningInput) == 1 else { continue }
        var pa = CA.addr(kAudioProcessPropertyPID); var pid: pid_t = 0; var sz = UInt32(4)
        AudioObjectGetPropertyData(p, &pa, 0, nil, &sz, &pid)
        if pid == me { continue }
        let bundle = CA.str(p, kAudioProcessPropertyBundleID) ?? ""
        var nameBuf = [CChar](repeating: 0, count: 256); proc_name(pid, &nameBuf, 256)
        let pname = String(cString: nameBuf)
        if ignore.contains(where: { !$0.isEmpty && (bundle.localizedCaseInsensitiveContains($0) || pname.localizedCaseInsensitiveContains($0)) }) { continue }
        for d in CA.ids(p, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput) { out.insert(d) }
    }
    return out
}

func clamshellClosed() -> Bool {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    defer { IOObjectRelease(svc) }
    guard svc != 0, let v = IORegistryEntryCreateCFProperty(svc, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool else { return false }
    return v
}

// MARK: - Microphone follower

final class MicFollower {
    // One running capture of one device; its converter resamples to 48 kHz mono.
    final class Capture {
        let dev: InputDevice, proc: AudioDeviceIOProcID, gen: Int, conv: AVAudioConverter, inF: AVAudioFormat, since: Double
        init(dev: InputDevice, proc: AudioDeviceIOProcID, gen: Int, conv: AVAudioConverter, inF: AVAudioFormat, since: Double) {
            self.dev = dev; self.proc = proc; self.gen = gen; self.conv = conv; self.inF = inF; self.since = since
        }
        func stop() { AudioDeviceStop(dev.id, proc); AudioDeviceDestroyIOProcID(dev.id, proc) }
    }

    let track: AudioTrack
    let q = DispatchQueue(label: "steadyrec.mic", qos: .userInitiated)
    let ignore: [String]
    let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
    var active: Capture?          // device whose audio goes into the track
    var pending: Capture?         // device being switched to; takes over on its first callback (make-before-break)
    var current: InputDevice? { pending?.dev ?? active?.dev }
    var lastCallback = 0.0
    var zeroSince: Double? = nil
    var benched: [AudioObjectID: Double] = [:]   // device -> rel time until which it is skipped
    var generation = 0
    var stopped = false
    var timer: DispatchSourceTimer?
    var nextOffset: Double = -1                  // expected rel time of the next converted frame
    var lastInUse: [String] = []

    init(track: AudioTrack, ignore: [String]) { self.track = track; self.ignore = ignore }

    func start() {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        for sel in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices, kAudioHardwarePropertyProcessObjectList] {
            var a = CA.addr(sel)
            AudioObjectAddPropertyListenerBlock(sys, &a, q) { [weak self] _, _ in self?.reselect(reason: "hw-change") }
        }
        q.sync { reselect(reason: "start") }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in self?.watchdog() }
        t.resume(); timer = t
    }

    func shutdown() {
        q.sync { stopped = true; timer?.cancel(); pending?.stop(); active?.stop(); pending = nil; active = nil }
    }

    func choose() -> InputDevice? {
        let r = Timeline.shared.rel()
        let all = listInputs().filter { (benched[$0.id] ?? -1) < r }
        guard !all.isEmpty else { return nil }
        let closed = clamshellClosed()
        let defID = CA.u32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice) ?? 0
        // Hardware-muted built-in mic (lid closed) only counts when nothing else is there.
        let usable = all.filter { !(closed && $0.builtIn) }
        let inUse = devicesInUseByOthers(ignore: ignore)
        let used = usable.filter { inUse.contains($0.id) }
        let names = all.filter { inUse.contains($0.id) }.map(\.name).sorted()
        if names != lastInUse { lastInUse = names; event("mic_in_use_by_apps", ["devices": names]) }
        if let d = used.first(where: { $0.id == defID }) { return d }
        if let d = used.sorted(by: { $0.rank < $1.rank }).first { return d }
        if let d = usable.first(where: { $0.id == defID && !$0.virtual }) { return d }
        if let d = usable.filter({ !$0.virtual }).sorted(by: { $0.rank < $1.rank }).first { return d }
        if let d = usable.first(where: { $0.id == defID }) { return d }
        return all.first(where: { $0.builtIn }) ?? all.first(where: { $0.id == defID })
    }

    func reselect(reason: String) {
        guard !stopped else { return }
        guard let pick = choose() else {
            if current != nil { event("mic_none", ["reason": reason]); pending?.stop(); active?.stop(); pending = nil; active = nil }
            return
        }
        if pick.id == current?.id { return }
        event("mic_switch", ["from": current?.description ?? "-", "to": pick.description, "reason": reason, "clamshell": clamshellClosed()])
        if pick.id == active?.dev.id { pending?.stop(); pending = nil; return }
        startDevice(pick)
    }

    func startDevice(_ dev: InputDevice) {
        pending?.stop(); pending = nil
        generation += 1
        let gen = generation
        let rate = CA.f64(dev.id, kAudioDevicePropertyNominalSampleRate) ?? 48000
        guard let inF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: inF, to: outFormat) else { event("mic_error", ["what": "converter", "dev": dev.description]); return }
        var newProc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&newProc, dev.id, nil) { [weak self] _, inData, inTime, _, _ in
            guard let self else { return }
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            var frames = 0
            for b in abl where b.mNumberChannels > 0 { frames = Int(b.mDataByteSize) / 4 / Int(b.mNumberChannels); break }
            guard frames > 0 else { return }
            var mono = [Float](repeating: 0, count: frames)
            var totalCh = 0
            for b in abl {
                let nc = Int(b.mNumberChannels); guard nc > 0, let p = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let n = min(frames, Int(b.mDataByteSize) / 4 / nc)
                for i in 0..<n { var s: Float = 0; for c in 0..<nc { s += p[i * nc + c] }; mono[i] += s }
                totalCh += nc
            }
            if totalCh > 1 { let k = 1 / Float(totalCh); for i in 0..<frames { mono[i] *= k } }
            let host = inTime.pointee.mHostTime
            self.q.async { self.consume(mono, host: host, gen: gen) }
        }
        guard status == noErr, let newProc else { event("mic_error", ["what": "ioproc", "status": status, "dev": dev.description]); bench(dev.id, 10); return }
        let st = AudioDeviceStart(dev.id, newProc)
        guard st == noErr else {
            AudioDeviceDestroyIOProcID(dev.id, newProc)
            event("mic_error", ["what": "start", "status": st, "dev": dev.description]); bench(dev.id, 10); return
        }
        let cap = Capture(dev: dev, proc: newProc, gen: gen, conv: conv, inF: inF, since: Timeline.shared.rel())
        if active == nil { active = cap; lastCallback = cap.since; zeroSince = nil; nextOffset = -1 } else { pending = cap }
    }

    func bench(_ id: AudioObjectID, _ secs: Double) { benched[id] = Timeline.shared.rel() + secs }

    func consume(_ mono: [Float], host: UInt64, gen: Int) {
        guard !stopped else { return }
        if let p = pending, p.gen == gen {
            // New device is live: hand over, then release the old one.
            let old = active
            active = p; pending = nil; zeroSince = nil
            old?.stop()
            event("mic_live", ["dev": p.dev.description, "after_ms": Int((Timeline.shared.rel() - p.since) * 1000)])
        }
        guard let cap = active, cap.gen == gen else { return }
        let rel = Timeline.shared.relHostTicks(host)
        lastCallback = Timeline.shared.rel()
        var peak: Float = 0; for v in mono { peak = max(peak, abs(v)) }
        if peak < 1e-7 { if zeroSince == nil { zeroSince = rel } } else { zeroSince = nil }
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: cap.inF, frameCapacity: AVAudioFrameCount(mono.count)) else { return }
        inBuf.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { inBuf.floatChannelData![0].update(from: $0.baseAddress!, count: mono.count) }
        let capFrames = AVAudioFrameCount(Double(mono.count) * sampleRate / cap.inF.sampleRate + 64)
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capFrames) else { return }
        var fed = false
        cap.conv.convert(to: outBuf, error: nil) { _, st in
            if fed { st.pointee = .noDataNow; return nil }
            fed = true; st.pointee = .haveData; return inBuf
        }
        let n = Int(outBuf.frameLength); guard n > 0 else { return }
        let out = Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: n))
        // Place by host time only at a start or after a real gap; otherwise append contiguously.
        let place = (nextOffset < 0 || abs(rel - nextOffset) > 0.06) ? rel : nextOffset
        track.push(out, rel: place)
        nextOffset = place + Double(n) / sampleRate
    }

    func watchdog() {
        guard !stopped else { return }
        let r = Timeline.shared.rel()
        if let p = pending, r - p.since > 1.5 {
            event("mic_error", ["what": "no-callbacks", "dev": p.dev.description]); p.stop(); pending = nil; bench(p.dev.id, 20)
        }
        guard let cur = active else { reselect(reason: "retry"); return }
        if CA.u32(cur.dev.id, kAudioDevicePropertyDeviceIsAlive) ?? 0 != 1 {
            event("mic_dead", ["dev": cur.dev.description]); cur.stop(); active = nil; reselect(reason: "device-gone"); return
        }
        if r - lastCallback > 1.5 && r - cur.since > 1.5 {
            event("mic_stalled", ["dev": cur.dev.description, "sec": r - lastCallback]); bench(cur.dev.id, 20)
            cur.stop(); active = nil; reselect(reason: "stalled"); return
        }
        // Digital zeros for 3 s means the device is muted by hardware (e.g. built-in mic with the lid closed).
        if let z = zeroSince, r - z > 3, !devicesInUseByOthers(ignore: ignore).contains(cur.dev.id), listInputs().contains(where: { $0.id != cur.dev.id && !$0.virtual && !($0.builtIn && clamshellClosed()) && (benched[$0.id] ?? -1) < r }) {
            event("mic_silent", ["dev": cur.dev.description]); bench(cur.dev.id, 30); zeroSince = nil; reselect(reason: "digital-silence"); return
        }
        reselect(reason: "poll")
    }
}

// MARK: - Screen + system audio (ScreenCaptureKit)

final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    let writer: Writer
    let vq = DispatchQueue(label: "steadyrec.video", qos: .userInitiated)
    let aq = DispatchQueue(label: "steadyrec.sysaudio", qos: .userInitiated)
    var stream: SCStream?
    var restarting = false
    var stopped = false
    var sysNext: Double = -1
    init(writer: Writer) { self.writer = writer }

    static func mainDisplay() async -> SCDisplay? {
        guard let c = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return nil }
        return c.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? c.displays.first
    }

    func start() async {
        guard !stopped else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            event("screen_unavailable"); scheduleRestart(5); return
        }
        let mine = content.applications.filter { $0.processID == getpid() }
        let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = writer.width; cfg.height = writer.height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(writer.fps))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.queueDepth = 6; cfg.showsCursor = true
        cfg.capturesAudio = true; cfg.sampleRate = Int(sampleRate); cfg.channelCount = 2; cfg.excludesCurrentProcessAudio = true
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: vq)
            try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: aq)
            try await s.startCapture()
            stream = s; sysNext = -1
            event("screen_started", ["display": display.displayID, "w": display.width, "h": display.height])
        } catch {
            event("screen_error", ["error": error.localizedDescription]); scheduleRestart(3)
        }
    }

    func scheduleRestart(_ secs: Double) {
        guard !restarting, !stopped else { return }
        restarting = true
        DispatchQueue.global().asyncAfter(deadline: .now() + secs) { [self] in
            restarting = false
            Task { if let s = stream { try? await s.stopCapture() }; stream = nil; await start() }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        event("screen_stopped", ["error": error.localizedDescription]); self.stream = nil; scheduleRestart(1)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid else { return }
        let rel = Timeline.shared.rel(CMSampleBufferGetPresentationTimeStamp(sb))
        if type == .screen {
            guard let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = att.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
                  let pb = CMSampleBufferGetImageBuffer(sb) else { return }
            writer.appendVideo(pb, rel: rel)
        } else if type == .audio {
            guard let samples = ScreenCapture.interleaved(sb) else { return }
            let place = (sysNext < 0 || abs(rel - sysNext) > 0.06) ? rel : sysNext
            writer.sysTrack.push(samples, rel: place)
            sysNext = place + Double(samples.count / 2) / sampleRate
        }
    }

    static func interleaved(_ sb: CMSampleBuffer) -> [Float]? {
        guard let fmt = CMSampleBufferGetFormatDescription(sb), let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 else { return nil }
        var size = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: &size, bufferListOut: nil, bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16); defer { raw.deallocate() }
        let ablp = raw.assumingMemoryBound(to: AudioBufferList.self)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: ablp, bufferListSize: size, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block) == noErr else { return nil }
        let abl = UnsafeMutableAudioBufferListPointer(ablp)
        let frames = CMSampleBufferGetNumSamples(sb)
        var out = [Float](repeating: 0, count: frames * 2)
        if abl.count >= 2 {
            for c in 0..<2 { if let p = abl[c].mData?.assumingMemoryBound(to: Float.self) { for i in 0..<frames { out[i * 2 + c] = p[i] } } }
        } else if let p = abl[0].mData?.assumingMemoryBound(to: Float.self) {
            let nc = Int(abl[0].mNumberChannels)
            for i in 0..<frames { out[i * 2] = p[i * nc]; out[i * 2 + 1] = p[i * nc + min(1, nc - 1)] }
        }
        return out
    }

    func stop() async { stopped = true; if let s = stream { try? await s.stopCapture() }; stream = nil }
}

// MARK: - Main

func writeStatus(_ d: [String: Any]) {
    var d = d; d["updated"] = now(); d["pid"] = Int(getpid()); d["t0_epoch"] = Timeline.shared.t0Epoch
    if let data = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted, .sortedKeys]) {
        let tmp = runDir.appendingPathComponent("status.json.tmp")
        try? data.write(to: tmp); _ = try? FileManager.default.replaceItemAt(runDir.appendingPathComponent("status.json"), withItemAt: tmp)
    }
}

func dbfs(_ x: Float) -> Double { x > 0 ? (20 * log10(Double(x)) * 10).rounded() / 10 : -200 }

func outputSize(maxWidth: Int) -> (Int, Int) {
    let id = CGMainDisplayID()
    var w = Int(CGDisplayPixelsWide(id)), h = Int(CGDisplayPixelsHigh(id))
    if let mode = CGDisplayCopyDisplayMode(id) { w = mode.pixelWidth; h = mode.pixelHeight }
    if w <= 0 || h <= 0 { w = 1920; h = 1200 }
    if w > maxWidth { h = h * maxWidth / w; w = maxWidth }
    return (w & ~1, h & ~1)
}

// MARK: - Process model: detach (own TCC responsibility) -> supervise (restart on crash) -> record

@_silgen_name("responsibility_spawnattrs_setdisclaim")
func responsibility_spawnattrs_setdisclaim(_ attrs: UnsafeMutablePointer<posix_spawnattr_t?>, _ disclaim: Int32) -> Int32

func spawnSelf(_ mode: String, disclaim: Bool) -> pid_t {
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    // Children must not inherit the blocked/ignored signal state of the dispatch thread that spawns them.
    var empty = sigset_t(); sigemptyset(&empty); posix_spawnattr_setsigmask(&attr, &empty)
    var defs = sigset_t(); sigemptyset(&defs); sigaddset(&defs, SIGINT); sigaddset(&defs, SIGTERM); posix_spawnattr_setsigdefault(&attr, &defs)
    var flags = Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
    if disclaim { _ = responsibility_spawnattrs_setdisclaim(&attr, 1); flags |= Int16(POSIX_SPAWN_SETSID) }
    posix_spawnattr_setflags(&attr, flags)
    var fa: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fa)
    let log = runDir.appendingPathComponent("steadyrecd.log").path
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&fa, 1, log, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    posix_spawn_file_actions_adddup2(&fa, 1, 2)
    let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let args: [UnsafeMutablePointer<CChar>?] = [strdup(exe), strdup(mode), nil]
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, exe, &fa, &attr, args, environ)
    args.forEach { free($0) }
    posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&attr)
    return rc == 0 ? pid : -1
}

func requestActive() -> Bool {
    guard let d = try? Data(contentsOf: runDir.appendingPathComponent("request.json")), let r = try? JSONDecoder().decode(Request.self, from: d) else { return false }
    return r.active
}

func supervise() -> Never {
    try? "\(getpid())".write(to: runDir.appendingPathComponent("supervisor.pid"), atomically: true, encoding: .utf8)
    var child: pid_t = 0
    for sig in [SIGINT, SIGTERM] { signal(sig, SIG_IGN) }
    let fwd = { (s: Int32) in if child > 0 { kill(child, SIGINT) } }
    let srcs = [SIGINT, SIGTERM].map { sig -> DispatchSourceSignal in
        let src = DispatchSource.makeSignalSource(signal: sig, queue: DispatchQueue.global()); src.setEventHandler { fwd(sig) }; src.resume(); return src
    }
    var restarts = 0
    while requestActive() {
        child = spawnSelf("record", disclaim: false)
        guard child > 0 else { break }
        var st: Int32 = 0
        while waitpid(child, &st, 0) < 0 && errno == EINTR {}
        let code = (st & 0x7f) == 0 ? (st >> 8) & 0xff : 128 + (st & 0x7f)
        child = 0
        if code == 0 || !requestActive() { break }
        restarts += 1
        FileHandle.standardError.write(Data("\(now()) recorder exited with \(code), restart #\(restarts)\n".utf8))
        sleep(1)
    }
    _ = srcs
    try? FileManager.default.removeItem(at: runDir.appendingPathComponent("supervisor.pid"))
    exit(0)
}

// Runs as its own process so that macOS attributes the request to SteadyRec, not to the terminal that started it.
func permissions(ask: Bool) async -> Never {
    var screen = CGPreflightScreenCaptureAccess()
    if ask {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { _ = await AVCaptureDevice.requestAccess(for: .audio) }
        if !screen { screen = CGRequestScreenCaptureAccess() }
    }
    let mic = AVCaptureDevice.authorizationStatus(for: .audio)
    let d: [String: Any] = ["pid": Int(getpid()), "screen": screen, "microphone": mic == .authorized, "microphone_asked": mic != .notDetermined]
    if let data = try? JSONSerialization.data(withJSONObject: d) { try? data.write(to: runDir.appendingPathComponent("permissions.json"), options: .atomic) }
    exit(0)
}

@main
struct Main {
    static func main() async {
        try? FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        let mode = CommandLine.arguments.dropFirst().first ?? "record"
        if mode == "detach" { let p = spawnSelf("supervise", disclaim: true); print(p); exit(p > 0 ? 0 : 1) }
        if mode == "supervise" { supervise() }
        if mode == "ask" || mode == "check" { let p = spawnSelf("permissions-" + mode, disclaim: true); print(p); exit(p > 0 ? 0 : 1) }
        if mode.hasPrefix("permissions-") { await permissions(ask: mode.hasSuffix("ask")) }
        setpriority(PRIO_PROCESS, 0, 0)
        let reqURL = runDir.appendingPathComponent("request.json")
        guard let rd = try? Data(contentsOf: reqURL), let req = try? JSONDecoder().decode(Request.self, from: rd), req.active else {
            writeStatus(["state": "idle", "note": "no active request"]); exit(0)
        }
        // A restart after a crash continues into a new part file instead of overwriting.
        var url = URL(fileURLWithPath: req.out)
        var part = 1
        while FileManager.default.fileExists(atPath: url.path) {
            part += 1
            let base = req.out.hasSuffix(".raw.mov") ? String(req.out.dropLast(8)) : (req.out as NSString).deletingPathExtension
            url = URL(fileURLWithPath: base + "-part\(part).raw.mov")
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let evURL = URL(fileURLWithPath: url.path + ".events.jsonl")
        FileManager.default.createFile(atPath: evURL.path, contents: nil)
        eventsHandle = try? FileHandle(forWritingTo: evURL); eventsHandle?.seekToEndOfFile()

        let fps = req.fps ?? 15
        let (w, h) = outputSize(maxWidth: req.maxWidth ?? 1920)
        Timeline.shared.start()
        let writer: Writer
        do { writer = try Writer(url: url, width: w, height: h, fps: fps, bitrate: req.videoBitrate ?? 2_500_000) }
        catch { writeStatus(["state": "error", "error": "\(error)"]); exit(2) }
        event("start", ["file": url.path, "w": w, "h": h, "fps": fps, "part": part, "clamshell": clamshellClosed()])

        let ignore = ["corespeechd", "steadyrecd"] + (req.ignore ?? [])
        let mic = MicFollower(track: writer.micTrack, ignore: ignore)
        mic.start()
        let screen = ScreenCapture(writer: writer)
        await screen.start()

        let startedISO = now()
        writeStatus(["state": "recording", "file": url.path, "events": evURL.path, "started": startedISO, "seconds": 0,
                     "mic_device": mic.current?.description ?? "none", "clamshell": clamshellClosed()])
        let hb = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "steadyrec.hb"))
        hb.schedule(deadline: .now() + 0.5, repeating: 0.5)
        var tick = 0
        hb.setEventHandler {
            writer.heartbeatVideo()
            tick += 1
            guard tick % 10 == 0 else { return }
            let mp = writer.micTrack.takePeak(), sp = writer.sysTrack.takePeak()
            writeStatus(["state": "recording", "file": url.path, "events": evURL.path, "started": startedISO, "seconds": Int(Timeline.shared.rel()),
                         "mic_device": mic.current?.description ?? "none", "mic_peak_dbfs_5s": dbfs(mp), "system_peak_dbfs_5s": dbfs(sp),
                         "video_frames": writer.videoFrames, "mic_gaps": writer.micTrack.gapCount, "system_gaps": writer.sysTrack.gapCount,
                         "writer_failed": writer.failed, "clamshell": clamshellClosed()])
            event("level", ["mic": dbfs(mp), "system": dbfs(sp), "mic_device": mic.current?.name ?? "none"])
        }
        hb.resume()

        let stopSem = DispatchSemaphore(value: 0)
        var signalSources: [DispatchSourceSignal] = []
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: DispatchQueue.global(qos: .userInitiated))
            src.setEventHandler { stopSem.signal() }
            src.resume()
            signalSources.append(src)
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { stopSem.wait(); c.resume() }
        }
        withExtendedLifetime(signalSources) { hb.cancel() }
        await screen.stop()
        mic.shutdown()
        let done = DispatchSemaphore(value: 0)
        writer.finish { done.signal() }
        _ = done.wait(timeout: .now() + 30)
        let ok = writer.asset.status == .completed
        event("stop", ["ok": ok, "seconds": Timeline.shared.rel(), "mic_gap_frames": writer.micTrack.gapFrames, "system_gap_frames": writer.sysTrack.gapFrames,
                       "mic_nonzero_frames": writer.micTrack.nonZeroFrames, "system_nonzero_frames": writer.sysTrack.nonZeroFrames,
                       "mic_dropped": writer.micTrack.droppedFrames, "system_dropped": writer.sysTrack.droppedFrames, "video_frames": writer.videoFrames])
        logQueue.sync { try? eventsHandle?.synchronize() }
        writeStatus(["state": ok ? "stopped" : "error", "file": url.path, "events": evURL.path, "started": startedISO, "seconds": Int(Timeline.shared.rel()),
                     "error": writer.asset.error?.localizedDescription ?? ""])
        exit(ok ? 0 : 3)
    }
}

// audioctl: test helper. list | get-default | set-default input|output <name> | tone <output name> <hz> <secs> [dbfs] | hold <input name> <secs> | peak <input name> <secs> | multi-output <new name> <output name> <secs>
import AudioToolbox
import CoreAudio
import Foundation

func addr(_ s: AudioObjectPropertySelector, _ sc: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: s, mScope: sc, mElement: kAudioObjectPropertyElementMain)
}
func devices() -> [AudioObjectID] {
    var a = addr(kAudioHardwarePropertyDevices); var sz: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz)
    var ids = [AudioObjectID](repeating: 0, count: Int(sz) / 4)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &ids); return ids
}
func name(_ d: AudioObjectID) -> String {
    var a = addr(kAudioObjectPropertyName); var v: Unmanaged<CFString>?; var sz = UInt32(8)
    AudioObjectGetPropertyData(d, &a, 0, nil, &sz, &v); return (v?.takeRetainedValue() as String?) ?? "?"
}
func chans(_ d: AudioObjectID, _ sc: AudioObjectPropertyScope) -> Int {
    var a = addr(kAudioDevicePropertyStreamConfiguration, sc); var sz: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(d, &a, 0, nil, &sz) == noErr, sz > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(sz), alignment: 16); defer { raw.deallocate() }
    AudioObjectGetPropertyData(d, &a, 0, nil, &sz, raw)
    return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
}
func find(_ n: String, _ sc: AudioObjectPropertyScope) -> AudioObjectID? { devices().first { name($0) == n && chans($0, sc) > 0 } }
func getDefault(_ sel: AudioObjectPropertySelector) -> AudioObjectID {
    var a = addr(sel); var v: AudioObjectID = 0; var sz = UInt32(4)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &v); return v
}
func setDefault(_ sel: AudioObjectPropertySelector, _ d: AudioObjectID) -> OSStatus {
    var a = addr(sel); var v = d
    return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, 4, &v)
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first ?? "list" {
case "list":
    for d in devices() { print("\(d)\t\(name(d))\tin=\(chans(d, kAudioObjectPropertyScopeInput))\tout=\(chans(d, kAudioObjectPropertyScopeOutput))") }
case "get-default":
    print("input=\(name(getDefault(kAudioHardwarePropertyDefaultInputDevice)))")
    print("output=\(name(getDefault(kAudioHardwarePropertyDefaultOutputDevice)))")
case "set-default":
    let isIn = args[1] == "input"
    guard let d = find(args[2], isIn ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput) else { print("no device"); exit(1) }
    let st = setDefault(isIn ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice, d)
    if !isIn { _ = setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, d) }
    // Some virtual devices accept the call but cannot be the default, so read the result back.
    usleep(200_000)
    let done = st == noErr && getDefault(isIn ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice) == d
    print(done ? "ok" : "not switched (\(st))"); exit(done ? 0 : 1)
case "tone":
    // Output-only sine via an AudioQueue bound to one device, so it never plays on speakers and never looks like a mic user.
    guard let d = find(args[1], kAudioObjectPropertyScopeOutput) else { print("no device"); exit(1) }
    var ua = addr(kAudioDevicePropertyDeviceUID); var uid: Unmanaged<CFString>?; var usz = UInt32(8)
    AudioObjectGetPropertyData(d, &ua, 0, nil, &usz, &uid)
    let hz = Double(args[2])!, secs = Double(args[3])!, amp = Float(pow(10, (Double(args.count > 4 ? args[4] : "-20")!) / 20))
    let sr = 48000.0
    var fmt = AudioStreamBasicDescription(mSampleRate: sr, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                          mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
    final class Gen { var phase = 0.0 }
    let g = Gen()
    var queue: AudioQueueRef?
    AudioQueueNewOutputWithDispatchQueue(&queue, &fmt, 0, DispatchQueue(label: "tone")) { q, buf in
        let n = Int(buf.pointee.mAudioDataBytesCapacity) / 4
        let p = buf.pointee.mAudioData.assumingMemoryBound(to: Float.self)
        for i in 0..<n { p[i] = amp * Float(sin(g.phase)); g.phase += 2 * .pi * hz / sr }
        g.phase = g.phase.truncatingRemainder(dividingBy: 2 * .pi)
        buf.pointee.mAudioDataByteSize = UInt32(n * 4)
        AudioQueueEnqueueBuffer(q, buf, 0, nil)
    }
    guard let queue else { print("queue failed"); exit(1) }
    var cfuid = uid!.takeRetainedValue()
    AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &cfuid, UInt32(MemoryLayout<CFString>.size))
    for _ in 0..<3 {
        var b: AudioQueueBufferRef?
        AudioQueueAllocateBuffer(queue, 4800 * 4, &b)
        if let b { let p = b.pointee.mAudioData.assumingMemoryBound(to: Float.self); for i in 0..<4800 { p[i] = 0 }; b.pointee.mAudioDataByteSize = 4800 * 4; AudioQueueEnqueueBuffer(queue, b, 0, nil) }
    }
    AudioQueueStart(queue, nil)
    Thread.sleep(forTimeInterval: secs)
    AudioQueueStop(queue, true)
case "hold":
    // Keeps an input device running like a meeting app would.
    guard let d = find(args[1], kAudioObjectPropertyScopeInput) else { print("no device"); exit(1) }
    var pid: AudioDeviceIOProcID?
    AudioDeviceCreateIOProcIDWithBlock(&pid, d, nil) { _, _, _, _, _ in }
    AudioDeviceStart(d, pid)
    Thread.sleep(forTimeInterval: Double(args[2])!)
    AudioDeviceStop(d, pid)
case "peak":
    // Peak dBFS seen on an input device over N seconds.
    guard let d = find(args[1], kAudioObjectPropertyScopeInput) else { print("no device"); exit(1) }
    var peak: Float = 0
    var pid: AudioDeviceIOProcID?
    AudioDeviceCreateIOProcIDWithBlock(&pid, d, nil) { _, inData, _, _, _ in
        for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData)) {
            if let p = b.mData?.assumingMemoryBound(to: Float.self) { for i in 0..<Int(b.mDataByteSize) / 4 { peak = max(peak, abs(p[i])) } }
        }
    }
    AudioDeviceStart(d, pid)
    Thread.sleep(forTimeInterval: Double(args[2])!)
    AudioDeviceStop(d, pid)
    print(peak > 0 ? 20 * log10(peak) : -200)
case "multi-output":
    // A temporary second output on top of a loopback device, so a real output switch stays silent.
    guard let d = find(args[2], kAudioObjectPropertyScopeOutput) else { print("no device"); exit(1) }
    var ua = addr(kAudioDevicePropertyDeviceUID); var uid: Unmanaged<CFString>?; var usz = UInt32(8)
    AudioObjectGetPropertyData(d, &ua, 0, nil, &usz, &uid)
    let desc: [String: Any] = [kAudioAggregateDeviceNameKey: args[1], kAudioAggregateDeviceUIDKey: "steadyrec-test-" + args[1], kAudioAggregateDeviceIsStackedKey: 1,
                               kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid!.takeRetainedValue() as String]]]
    var made: AudioObjectID = 0
    let st = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &made)
    guard st == noErr else { print("err \(st)"); exit(1) }
    signal(SIGTERM, SIG_IGN)
    let ended = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
    ended.setEventHandler { AudioHardwareDestroyAggregateDevice(made); exit(0) }
    ended.resume()
    Thread.sleep(forTimeInterval: Double(args[3])!)
    AudioHardwareDestroyAggregateDevice(made)
default:
    print("usage"); exit(2)
}

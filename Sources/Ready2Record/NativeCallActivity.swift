import CoreAudio
import Foundation

/// Public Core Audio process properties; no private telephony API or UI scraping.
struct NativeCallActivity {
    private static let identifiers: Set<String> = [
        "com.apple.mobilephone", "com.apple.FaceTime", "com.apple.TelephonyUtilities", "com.apple.avconferenced"
    ]
    struct Process: Sendable {
        let pid: pid_t
        let bundleID: String
        let input: Bool
        let output: Bool
    }
    struct Snapshot: Sendable {
        let processes: [Process]
        let complete: Bool
    }
    static func classify(_ snapshot: Snapshot, ownPID: pid_t = ProcessInfo.processInfo.processIdentifier) -> CallSessionState.Signal {
        // Telephone/FaceTime can delegate IO to Apple's native call service.
        let native = snapshot.processes.filter { $0.pid != ownPID && identifiers.contains($0.bundleID) }
        if native.contains(where: { $0.input && $0.output }) { return .active }
        // Missing properties and one-way IO (e.g. mute/hold) never stop an active recording.
        if !snapshot.complete || native.contains(where: { $0.input || $0.output }) { return .uncertain }
        return .inactive
    }

    static func snapshot() -> Snapshot {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size % UInt32(MemoryLayout<AudioObjectID>.size) == 0 else { return Snapshot(processes: [], complete: false) }
        if size == 0 { return Snapshot(processes: [], complete: true) }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        let status = objects.withUnsafeMutableBytes { AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!) }
        guard status == noErr else { return Snapshot(processes: [], complete: false) }
        var processes: [Process] = []
        var complete = true
        for object in objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size) {
            guard let pid: Int32 = number(object, kAudioProcessPropertyPID),
                  let bundle = bundleID(object) else { complete = false; continue }
            // Unrelated processes' IO properties must not prevent native call-end detection.
            guard identifiers.contains(bundle),
                  pid != ProcessInfo.processInfo.processIdentifier else { continue }
            guard let input: UInt32 = number(object, kAudioProcessPropertyIsRunningInput),
                  let output: UInt32 = number(object, kAudioProcessPropertyIsRunningOutput) else { complete = false; continue }
            processes.append(Process(pid: pid, bundleID: bundle, input: input != 0, output: output != 0))
        }
        return Snapshot(processes: processes, complete: complete)
    }

    private static func number<T: FixedWidthInteger>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
        var result: T = 0
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutableBytes(of: &result) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!) }
        return status == noErr && size == MemoryLayout<T>.size ? result : nil
    }

    private static func bundleID(_ object: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

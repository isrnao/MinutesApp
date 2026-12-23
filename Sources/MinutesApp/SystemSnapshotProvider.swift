import CoreAudio
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import MinutesCore

/// 会議の検知に使う、システムの様子を読む（ふだんは 3 秒ごと）。メインスレッドの外で動かす。
nonisolated enum SystemSnapshotProvider {
    /// 電源の要求と、音を扱うプロセスを読む。ウィンドウの一覧は重いので、ここでは読まない（会議が見つかったときだけ読む）。
    @concurrent static func snapshot() async -> SystemSnapshot {
        SystemSnapshot(assertions: assertions(), audioProcesses: audioProcesses())
    }

    /// ウィンドウの一覧（題名は画面収録の許可があるときだけ入る）。
    @concurrent static func windows() async -> [SystemSnapshot.Window] {
        guard
            let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return [] }
        return list.compactMap { window in
            guard let owner = window[kCGWindowOwnerName as String] as? String else { return nil }
            let bounds = window[kCGWindowBounds as String] as? [String: Any]
            return SystemSnapshot.Window(
                ownerName: owner, title: window[kCGWindowName as String] as? String ?? "",
                width: bounds?["Width"] as? Double ?? 0, height: bounds?["Height"] as? Double ?? 0)
        }
    }

    static func assertions() -> [SystemSnapshot.Assertion] {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess, let dictionary = raw?.takeRetainedValue() else {
            return []
        }
        // キーは PID（CFNumber）、値は要求の辞書の配列。
        guard let byProcess = dictionary as? [NSNumber: [[String: Any]]] else { return [] }
        return byProcess.flatMap { pid, list in
            list.map { assertion in
                SystemSnapshot.Assertion(
                    pid: pid.int32Value, processName: assertion["Process Name"] as? String ?? "",
                    name: assertion["AssertName"] as? String ?? "", type: assertion["AssertType"] as? String ?? "")
            }
        }
    }

    static func audioProcesses() -> [SystemSnapshot.AudioProcess] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        return objects.compactMap { object in
            guard let bundleID = string(object, kAudioProcessPropertyBundleID), !bundleID.isEmpty else { return nil }
            let pid = value(object, kAudioProcessPropertyPID, as: pid_t.self) ?? -1
            let input = (value(object, kAudioProcessPropertyIsRunningInput, as: UInt32.self) ?? 0) != 0
            // 出力は会議の終わりを早めるときだけに使う。読めなければ動いているとみなし、早めない。
            let output = (value(object, kAudioProcessPropertyIsRunningOutput, as: UInt32.self) ?? 1) != 0
            return SystemSnapshot.AudioProcess(
                bundleID: bundleID, pid: pid, isRunningInput: input, isRunningOutput: output)
        }
    }

    /// 今音を出しているプロセス（手動の録音の候補）。
    static func audioOutputPIDs() -> [pid_t] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        return objects.compactMap { object in
            guard (value(object, kAudioProcessPropertyIsRunningOutput, as: UInt32.self) ?? 0) != 0 else { return nil }
            return value(object, kAudioProcessPropertyPID, as: pid_t.self)
        }
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var text: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &text) == noErr, let text else { return nil }
        return text.takeRetainedValue() as String
    }

    private static func value<T: FixedWidthInteger>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, as type: T.Type
    ) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var result = T.zero
        var size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result) == noErr else { return nil }
        return result
    }
}

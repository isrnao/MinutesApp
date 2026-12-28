import AppKit
import CoreAudio
import Foundation
import IOKit.pwr_mgt
import MinutesAudio
import MinutesCore

/// 会議の検知に使う、システムの様子を読む（ふだんは 3 秒ごと）。メインスレッドの外で動かす。
nonisolated enum SystemSnapshotProvider {
    /// 電源の要求と、音を扱うプロセスを読む。
    @concurrent static func snapshot() async -> SystemSnapshot {
        SystemSnapshot(assertions: assertions(), audioProcesses: audioProcesses())
    }

    static func assertions() -> [SystemSnapshot.Assertion] {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess, let dictionary = raw?.takeRetainedValue() else {
            return []
        }
        // キーは PID（CFNumber）、値は要求の辞書の配列。
        guard let byProcess = dictionary as? [NSNumber: [[String: Any]]] else { return [] }
        return byProcess.flatMap { pid, list -> [SystemSnapshot.Assertion] in
            guard let appID = appID(of: pid.int32Value, bundleID: nil) else { return [] }
            return list.map { .init(appID: appID, name: $0["AssertName"] as? String ?? "") }
        }
    }

    /// 音の入力か出力を動かしているプロセス。このアプリ自身と、アプリに属さないものは除く。一覧を読めなければ nil。
    static func audioProcesses() -> [SystemSnapshot.AudioProcess]? {
        audioObjects()?.compactMap { object in
            let input = (value(object, kAudioProcessPropertyIsRunningInput, as: UInt32.self) ?? 0) != 0
            // 読めなければ動いているとみなし、会議の終わりを早めない。
            let output = (value(object, kAudioProcessPropertyIsRunningOutput, as: UInt32.self) ?? 1) != 0
            guard input || output, let pid = value(object, kAudioProcessPropertyPID, as: pid_t.self),
                let appID = appID(of: pid, bundleID: string(object, kAudioProcessPropertyBundleID))
            else { return nil }
            return SystemSnapshot.AudioProcess(
                appID: appID, pid: pid, isRunningInput: input, isRunningOutput: output)
        }
    }

    /// 手動で録る相手の候補。
    struct Candidate: Equatable {
        var pid: pid_t
        var appID: String
        var name: String
    }

    /// 音を扱う、ふつうのアプリ。今マイクか音を使っているアプリを先にする。
    static func recordingCandidates() -> [Candidate] {
        var busy: [String: Int] = [:]
        for process in audioProcesses() ?? [] {
            busy[process.appID, default: 0] |= (process.isRunningInput ? 2 : 0) | (process.isRunningOutput ? 1 : 0)
        }
        var found: [String: Candidate] = [:]
        for object in audioObjects() ?? [] {
            guard let pid = value(object, kAudioProcessPropertyPID, as: pid_t.self),
                let appID = appID(of: pid, bundleID: string(object, kAudioProcessPropertyBundleID)),
                found[appID] == nil
            else { continue }
            if isSharedWebAudio(appID) {
                if busy[appID] != nil { found[appID] = Candidate(pid: pid, appID: appID, name: appName(of: pid)) }
            } else if let app = runningApp(of: pid), app.activationPolicy == .regular {
                found[appID] = Candidate(pid: app.processIdentifier, appID: appID, name: appName(of: pid))
            }
        }
        return found.values.sorted {
            let (left, right) = (busy[$0.appID, default: 0], busy[$1.appID, default: 0])
            return left == right ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : left > right
        }
    }

    /// 画面に出すアプリの名前。
    static func appName(of pid: pid_t) -> String {
        if let name = runningApp(of: pid)?.localizedName { return name }
        return ProcessSelection.owningApp(of: pid)?.deletingPathExtension().lastPathComponent ?? "Webブラウザー"
    }

    /// 補助のプロセスではなく、それが属するアプリ。
    private static func runningApp(of pid: pid_t) -> NSRunningApplication? {
        guard let url = ProcessSelection.owningApp(of: pid) else { return nil }
        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.path == url.path }
    }

    private static let webAudio = "com.apple.WebKit.GPU"
    private static func isSharedWebAudio(_ appID: String) -> Bool { appID.hasPrefix(webAudio) }

    /// プロセスが属するアプリの識別子。会議を開くことのないもの（このアプリ・OS の部品）は nil。
    private static func appID(of pid: pid_t, bundleID: String?) -> String? {
        guard pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        guard let url = ProcessSelection.owningApp(of: pid) else {
            // Safari などは、音をアプリの外の共用のプロセスで扱う。どのアプリのものかは分からないので、1 つずつ別に見る。
            return bundleID == webAudio ? "\(webAudio).\(pid)" : nil
        }
        // Siri やコントロールセンターなど。
        guard !url.path.hasPrefix("/System/Library/") else { return nil }
        let appID = Bundle(url: url)?.bundleIdentifier ?? url.lastPathComponent
        return appID == Bundle.main.bundleIdentifier ? nil : appID
    }

    private static func audioObjects() -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return nil }
        return Array(objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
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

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

    /// 手動録音は通話の判定から独立させる。出力中ならメニューバー常駐アプリや単独の再生プロセスも選べる。
    struct AudioSource {
        var pid: pid_t
        var appID: String?
        var name: String
        var availableBeforePlayback: Bool
        var input: Bool
        var output: Bool
    }

    struct Candidate: Equatable {
        var appID: String
        var name: String
        var target: ProcessSelection.Target

        var isPlaying: Bool {
            if case .outputs = target { return true }
            return false
        }
    }

    static func recordingCandidates() -> [Candidate] {
        let apps = NSWorkspace.shared.runningApplications
        let sources = (audioObjects() ?? []).compactMap { object -> AudioSource? in
            guard let pid = value(object, kAudioProcessPropertyPID, as: pid_t.self),
                pid > 0, pid != ProcessInfo.processInfo.processIdentifier
            else { return nil }
            let output = (value(object, kAudioProcessPropertyIsRunningOutput, as: UInt32.self) ?? 0) != 0
            let input = (value(object, kAudioProcessPropertyIsRunningInput, as: UInt32.self) ?? 0) != 0
            let bundleID = string(object, kAudioProcessPropertyBundleID)
            let owner = ProcessSelection.owningApp(of: pid)
            let app: NSRunningApplication?
            if let owner {
                app = apps.first { $0.bundleURL?.path == owner.path }
            } else {
                app = apps.first { $0.processIdentifier == pid }
            }
            let appID =
                owner.map { Bundle(url: $0)?.bundleIdentifier ?? $0.lastPathComponent }
                ?? (app?.activationPolicy == .regular ? app?.bundleIdentifier : nil)
            guard appID != AppIdentity.bundleIdentifier, bundleID != AppIdentity.bundleIdentifier else { return nil }
            let shared = owner == nil && bundleID == webAudio
            let regular = app?.activationPolicy == .regular && owner?.path.hasPrefix("/System/Library/") != true
            let name =
                app?.localizedName ?? owner?.deletingPathExtension().lastPathComponent
                ?? ProcessSelection.executableName(of: pid) ?? bundleID ?? "音声プロセス"
            return AudioSource(
                pid: pid, appID: shared ? "\(webAudio).\(pid)" : appID,
                name: shared ? "Webブラウザ（Safari など）" : name,
                availableBeforePlayback: regular || (shared && input), input: input, output: output)
        }
        return candidates(from: sources)
    }

    /// 同じアプリの出力をまとめる。所属が分からない音源は別々に録れるよう PID ごとに残す。
    static func candidates(from sources: [AudioSource]) -> [Candidate] {
        let selectable = sources.filter { $0.output || $0.availableBeforePlayback }
        let groups = Dictionary(grouping: selectable) { $0.appID ?? "process.\($0.pid)" }
        var result: [Candidate] = []
        for (id, group) in groups {
            let outputs = Set(group.filter(\.output).map(\.pid)).sorted()
            guard let source = group.first(where: \.output) ?? group.first(where: \.input) ?? group.first else {
                continue
            }
            let target: ProcessSelection.Target = outputs.isEmpty ? .application(source.pid) : .outputs(outputs)
            result.append(Candidate(appID: id, name: source.name, target: target))
        }
        let names = Dictionary(grouping: result, by: \.name)
        for index in result.indices where (names[result[index].name]?.count ?? 0) > 1 {
            if let pid = groups[result[index].appID]?.first?.pid { result[index].name += "（PID \(pid)）" }
        }
        return result.sorted {
            if $0.isPlaying != $1.isPlaying { return $0.isPlaying }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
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

import CoreAudio
import Darwin
import Foundation

/// タップする相手のプロセスを選ぶ。
///
/// 1. 音を扱うプロセスのうち、会議アプリの bundle の中の実行ファイルを持つものを全部集める
///    （Electron 系は親だけをタップすると無音）。
/// 2. Chromium の音声サービス（`--utility-sub-type=audio.mojom.AudioService`）があれば、ほかの `--type=` の子は、
///    今音を出しているものだけを残す。通話の音を自前の部品で鳴らすアプリ（Discord など）は、音声サービスがあっても、
///    相手の声を別の子から出す。カメラを扱う子（video_capture）は、音を出していても外す
///    （音声サービスと一緒にタップすると、集約デバイスが IO を回さない。macOS 14.6.1）。
/// 3. 録音の途中で音を出し始めたプロセスは、あとから加える（`playing(in:)`）。
package enum ProcessSelection {
    /// 手動で再生中の音源を選んだときは、Core Audio が示す出力プロセスを直接使う。
    package enum Target: Sendable, Equatable {
        case application(pid_t)
        case outputs([pid_t])

        package var pids: [pid_t] {
            switch self {
            case .application(let root): ProcessSelection.tapTargets(rootPID: root)
            case .outputs(let pids): ProcessSelection.audioRelevant(pids)
            }
        }

        /// 録る相手のアプリ。アプリに属さない共用のプロセス（WebKit の音声など）なら nil。
        package var app: URL? {
            switch self {
            case .application(let root): ProcessSelection.owningApp(of: root)
            case .outputs(let pids): pids.lazy.compactMap(ProcessSelection.owningApp).first
            }
        }
    }

    /// `app` のうち、今音を出していて、タップしてよいプロセス。
    package static func playing(in app: URL) -> [pid_t] {
        let found = pids(inBundle: app)
        return audioRelevant(found).filter(isPlaying)
    }

    package static func executableName(of pid: pid_t) -> String? {
        executablePath(pid).map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    package static func tapTargets(rootPID: pid_t) -> [pid_t] {
        // アプリに属さない共用のプロセス（WebKit の音声など）は、同じ種類のほかのプロセスを巻き込まないよう、それだけを録る。
        guard let app = owningApp(of: rootPID) else { return [rootPID] }
        let inBundle = pids(inBundle: app)
        let all = [rootPID] + inBundle.filter { $0 != rootPID }
        return audioRelevant(all)
    }

    /// プロセスが属するいちばん外側のアプリ。補助のプロセス（アプリの中の別のアプリ）も、元のアプリにまとめる。
    package static func owningApp(of pid: pid_t) -> URL? {
        executablePath(pid).flatMap(outermostApp(inPath:)).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    static func outermostApp(inPath path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard let end = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return "/" + parts[...end].joined(separator: "/")
    }

    /// bundle の中の実行ファイルを持ち、音を扱うプロセス。
    static func pids(inBundle bundleURL: URL) -> [pid_t] {
        // `owningApp` の場所は実行ファイルの実際のパスなので、そのまま比べる（リンクを解くと /private が落ちて合わなくなる）。
        let prefix = bundleURL.path + "/"
        return audioPIDs().filter { pid in
            guard let path = executablePath(pid) else { return false }
            return isInside(path: path, bundlePrefix: prefix)
        }
    }

    static func isInside(path: String, bundlePrefix: String) -> Bool {
        path.hasPrefix(bundlePrefix)
    }

    private static func audioRelevant(_ pids: [pid_t]) -> [pid_t] {
        audioRelevant(pids, arguments: arguments(of:), isPlaying: isPlaying)
    }

    /// Chromium の子プロセスの絞り込み。
    static func audioRelevant(
        _ pids: [pid_t], arguments: (pid_t) -> [String]?, isPlaying: (pid_t) -> Bool
    ) -> [pid_t] {
        let args = pids.map { (pid: $0, args: arguments($0) ?? []) }
        let audioService = "--utility-sub-type=audio.mojom.AudioService"
        guard args.contains(where: { $0.args.contains(audioService) }) else { return pids }
        return args.filter { entry in
            guard entry.args.contains(where: { $0.hasPrefix("--type=") }), !entry.args.contains(audioService) else {
                return true
            }
            let handlesCamera = entry.args.contains { $0.hasPrefix("--utility-sub-type=video_capture.") }
            return !handlesCamera && isPlaying(entry.pid)
        }.map(\.pid)
    }

    /// 音の出力を動かしているか（流している音が無音でも true）。
    private static func isPlaying(_ pid: pid_t) -> Bool {
        guard let object = processObject(for: pid) else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &running) == noErr && running != 0
    }

    /// プロセスの Core Audio のオブジェクト。音につながっていないか、終わっていれば nil。
    static func processObject(for pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var qualifier = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &qualifier, &size,
            &object)
        guard status == noErr, object != kAudioObjectUnknown else { return nil }
        return object
    }

    /// Core Audio につながっているプロセス。タップできるのは、この一覧にあるものだけ。
    /// 全プロセスの一覧（`proc_listpids`）は App Sandbox が拒み、親だけのタップ（無音）になるので使わない。
    private static func audioPIDs() -> [pid_t] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        address.mSelector = kAudioProcessPropertyPID
        return objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size).compactMap { object in
            var pid: pid_t = 0
            var length = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(object, &address, 0, nil, &length, &pid) == noErr, pid > 0 else {
                return nil
            }
            return pid
        }
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// 起動引数（`KERN_PROCARGS2`）。読めなければ nil。
    static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        // 並び: argc（4 バイト）・実行ファイルのパス・0 の詰め物・引数（0 区切り）…
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var result: [String] = []
        var start = index
        while index < size, result.count < Int(argc) {
            if buffer[index] == 0 {
                result.append(String(decoding: buffer[start..<index], as: UTF8.self))
                start = index + 1
            }
            index += 1
        }
        return result
    }
}

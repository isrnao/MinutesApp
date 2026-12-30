import Darwin
import Foundation

/// 同じ Mac 上のプロセス間で使う排他ロック。ファイルを開いている間だけ有効で、異常終了でも OS が解放する。
package final class FileLease: Sendable {
    private let descriptor: Int32

    /// 既存のモデル用ロックは内容を書き換えない。初回のみ作成し、常に同じファイルを排他で開く。
    static func acquireModelLock(at url: URL) throws -> FileLease? {
        do {
            return try FileLease(at: url, create: false, readOnly: true)
        } catch POSIXError.ENOENT {
            return try FileLease(at: url, create: true)
        }
    }

    /// 他の処理が使用中なら nil。権限やディスクのエラーは待たずに呼び出し元へ返す。
    package init?(at url: URL, create: Bool, readOnly: Bool = false) throws {
        if create {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let flags = (readOnly ? O_RDONLY : O_RDWR) | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK
        let fd = Darwin.open(url.path, create ? flags | O_CREAT : flags, 0o600)
        guard fd >= 0 else {
            let code = errno
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        descriptor = fd
    }

    deinit {
        // 閉じるだけだと、同じ瞬間に起動した子プロセスが、開いたファイルの写しを一瞬持ち、ロックが残る。先に外す。
        flock(descriptor, LOCK_UN)
        Darwin.close(descriptor)
    }
}

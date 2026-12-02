import CryptoKit
import Darwin
import Foundation

enum ProjectWriteLock {
    // The lock has a stable identity even when the underlying asset is replaced.
    // It lives in the per-user temporary directory, outside the project checkout.
    static func withLock<T>(for resource: URL, _ operation: () throws -> T) throws -> T {
        let canonicalPath = resource.resolvingSymlinksInPath().standardizedFileURL.path
        let id = SHA256.hash(data: Data(canonicalPath.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DECT-write-\(id).lock")
        let descriptor = Darwin.open(url.path, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw lockError() }
        defer { Darwin.close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            if errno != EINTR { throw lockError() }
        }
        return try operation()
    }

    private static func lockError() -> WorkspaceError {
        WorkspaceError(message: "无法锁定项目文件进行保存：\(String(cString: strerror(errno)))")
    }
}

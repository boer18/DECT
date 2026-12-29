import CryptoKit
import Darwin
import Foundation

enum ProjectWriteLock {
    private static let registryLock = NSLock()
    private static var pathLocks: [String: NSRecursiveLock] = [:]

    // The lock has a stable identity even when the underlying asset is replaced.
    // It lives in the per-user temporary directory, outside the project checkout.
    // Same-thread re-entrant calls reuse the outer flock instead of deadlocking,
    // while cross-thread and cross-process writes serialize strictly.
    static func withLock<T>(for resource: URL, _ operation: () throws -> T) throws -> T {
        let canonicalPath = resource.resolvingSymlinksInPath().standardizedFileURL.path
        let id = SHA256.hash(data: Data(canonicalPath.utf8)).map { String(format: "%02x", $0) }.joined()
        let pathLock = lock(for: id)
        pathLock.lock()
        defer { pathLock.unlock() }

        let threadKey = "DECT.writeLock.\(id)"
        let depth = (Thread.current.threadDictionary[threadKey] as? Int) ?? 0
        if depth > 0 {
            Thread.current.threadDictionary[threadKey] = depth + 1
            defer { Thread.current.threadDictionary[threadKey] = depth }
            return try operation()
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DECT-write-\(id).lock")
        let descriptor = Darwin.open(url.path, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw lockError() }
        defer { Darwin.close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            if errno != EINTR { throw lockError() }
        }
        Thread.current.threadDictionary[threadKey] = 1
        defer { Thread.current.threadDictionary.removeObject(forKey: threadKey) }
        return try operation()
    }

    private static func lock(for id: String) -> NSRecursiveLock {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = pathLocks[id] { return existing }
        let created = NSRecursiveLock()
        pathLocks[id] = created
        return created
    }

    private static func lockError() -> WorkspaceError {
        WorkspaceError(message: "无法锁定项目文件进行保存：\(String(cString: strerror(errno)))")
    }
}

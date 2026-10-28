import Foundation
import Darwin

/// Pins the original filesystem object while an undo entry exists. The descriptor prevents a
/// deleted inode from being recycled into an unrelated file with the same path and file number.
public final class FileIdentity: @unchecked Sendable {
    private static let budgetLock = NSLock()
    private static var pinnedCount = 0
    private static let maximumPinnedDescriptors = FileUndoCapture.maximumItems * 2
    public static var availableCaptureSlots: Int {
        budgetLock.lock(); defer { budgetLock.unlock() }
        return maximumPinnedDescriptors - pinnedCount
    }
    private let descriptor: Int32
    private let device: dev_t
    private let inode: ino_t
    private let birthSeconds: time_t
    private let birthNanoseconds: Int
    private let kind: mode_t

    public init(at url: URL) throws {
        Self.budgetLock.lock()
        let available = Self.pinnedCount < Self.maximumPinnedDescriptors
        if available { Self.pinnedCount += 1 }
        Self.budgetLock.unlock()
        guard available else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EMFILE)) }
        let descriptor = Darwin.open(url.path, O_EVTONLY | O_CLOEXEC | O_SYMLINK)
        guard descriptor >= 0 else {
            Self.releaseBudget()
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let failure = errno; Darwin.close(descriptor)
            Self.releaseBudget()
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure), userInfo: [NSFilePathErrorKey: url.path])
        }
        self.descriptor = descriptor
        device = info.st_dev; inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec; birthNanoseconds = info.st_birthtimespec.tv_nsec
        kind = info.st_mode & mode_t(S_IFMT)
    }

    deinit { Darwin.close(descriptor); Self.releaseBudget() }
    private static func releaseBudget() {
        budgetLock.lock(); pinnedCount -= 1; budgetLock.unlock()
    }

    static func sameObject(_ left: URL, _ right: URL) -> Bool {
        var a = stat(), b = stat()
        guard lstat(left.path, &a) == 0, lstat(right.path, &b) == 0 else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
            && a.st_birthtimespec.tv_sec == b.st_birthtimespec.tv_sec
            && a.st_birthtimespec.tv_nsec == b.st_birthtimespec.tv_nsec
            && a.st_mode & mode_t(S_IFMT) == b.st_mode & mode_t(S_IFMT)
    }

    /// Deliberately excludes modification time and size: editing a file or a folder's children
    /// does not turn it into a different filesystem object. Inspect links themselves, not targets.
    public func matches(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_dev == device && info.st_ino == inode
            && info.st_birthtimespec.tv_sec == birthSeconds
            && info.st_birthtimespec.tv_nsec == birthNanoseconds
            && info.st_mode & mode_t(S_IFMT) == kind
    }
}

/// Stores identity once when the original operation completes. Retrying a failed undo must retain
/// this instance instead of capturing whichever file happens to occupy the path at retry time.
public struct FileUndoItem: Sendable {
    public let current: URL
    public let original: URL
    public let identity: FileIdentity?
    public let recordedAt: Date

    public init(current: URL, original: URL) {
        self.current = current; self.original = original
        recordedAt = Date()
        identity = try? FileIdentity(at: current)
    }

    public var isNoOp: Bool { current.standardizedFileURL == original.standardizedFileURL }

    public func restore() throws {
        guard let identity, identity.matches(current) else { throw FileOperationError.undoItemChanged(current) }
        try FileOperations.restoreMovedItem(from: current, to: original, identity: identity)
    }
}

/// A task-scoped recorder captures each object immediately after its operation, rather than
/// learning all identities after a potentially long batch has finished. Budgets bound the open
/// descriptor count: one bounded history budget plus one in-progress capture budget globally.
public final class FileUndoCapture: @unchecked Sendable {
    public static let maximumItems: Int = {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 64 }
        let softLimit = Int(min(limit.rlim_cur, rlim_t(1_000_000)))
        // Reserve 128 descriptors for normal application I/O. On low-limit systems reserve
        // half the table instead. History and a concurrent capture each receive half the rest.
        let reserved = softLimit >= 256 ? 128 : softLimit / 2
        return min(1024, max(1, (softLimit - reserved) / 2))
    }()
    private struct Key: Hashable {
        let current: String
        let original: String
        init(_ current: URL, _ original: URL) {
            self.current = current.standardizedFileURL.path; self.original = original.standardizedFileURL.path
        }
    }
    private let lock = NSLock()
    private var items: [Key: FileUndoItem] = [:]
    private var tooLarge = false
    public init() {}
    public func record(current: URL, original: URL) {
        guard current.standardizedFileURL != original.standardizedFileURL else { return }
        lock.lock(); defer { lock.unlock() }
        guard !tooLarge else { return }
        let key = Key(current, original)
        if items[key] == nil && items.count >= Self.maximumItems {
            tooLarge = true; items.removeAll(); return
        }
        items[key] = FileUndoItem(current: current, original: original)
    }
    public func recorded(current: URL, original: URL) -> FileUndoItem? {
        lock.lock(); defer { lock.unlock() }
        return items[Key(current, original)]
    }
}

public enum FileUndoRecording {
    @TaskLocal public static var capture: FileUndoCapture?
}

public struct FileUndoFailure: LocalizedError {
    public let underlying: Error
    public let pending: [FileUndoItem]
    public let completed: [String]
    public init(underlying: Error, pending: [FileUndoItem], completed: [String]) {
        self.underlying = underlying; self.pending = pending; self.completed = completed
    }
    public var errorDescription: String? {
        underlying.localizedDescription + (completed.isEmpty ? "" : "\n已撤销：" + completed.joined(separator: "、"))
    }
}

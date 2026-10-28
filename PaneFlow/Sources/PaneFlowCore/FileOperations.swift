import Foundation
import CryptoKit

public enum FileOperationError: LocalizedError {
    case invalidName(String), collision(URL), recursiveDestination, noItems, archiveFailed(String)
    case batchFailed(String), trashLocationUnavailable, undoItemChanged(URL)
    public var errorDescription: String? {
        switch self {
        case .invalidName(let name): return "文件名无效：\(name)"
        case .collision(let url): return "目标已存在，未覆盖：\(url.lastPathComponent)"
        case .recursiveDestination: return "不能把文件夹放到自身或其子目录中。"
        case .noItems: return "请先选择文件。"
        case .archiveFailed(let text): return "创建压缩包失败：\(text)"
        case .batchFailed(let text): return "批量重命名失败：\(text)"
        case .trashLocationUnavailable: return "文件已移入废纸篓，但系统未返回恢复路径；请在废纸篓中手动放回，无法自动撤销。"
        case .undoItemChanged(let url): return "无法撤销：原文件已被移除或替换，未移动当前位置的其他文件：\(url.path)"
        }
    }
}

public struct RenameItem: Identifiable, Hashable, Sendable {
    public var id: URL { source }
    public let source: URL
    public let destination: URL
    public init(source: URL, destination: URL) { self.source = source; self.destination = destination }
}

public enum FileOperations {
    private static var fm: FileManager { .default }
    public static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains(":"),
              !name.contains("\0") else { throw FileOperationError.invalidName(name) }
        // Length limits depend on the destination filesystem. A UTF-8 byte limit here rejects
        // valid local Unicode names; the actual create/rename operation reports filesystem errors.
    }
    private static func exists(_ url: URL) -> Bool {
        // attributes also detects dangling symlinks, unlike fileExists(atPath:).
        (try? fm.attributesOfItem(atPath: url.path)) != nil
    }
    private static func requireAbsent(_ destination: URL) throws {
        if exists(destination) { throw FileOperationError.collision(destination) }
    }
    private static func validateTransfer(_ source: URL, destination: URL) throws {
        try requireAbsent(destination)
        let origin = source.resolvingSymlinksInPath().standardizedFileURL.path
        let target = destination.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(destination.lastPathComponent).standardizedFileURL.path
        let resource = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if resource.isDirectory == true && resource.isSymbolicLink != true &&
            (target == origin || target.hasPrefix(origin.hasSuffix("/") ? origin : origin + "/")) {
            throw FileOperationError.recursiveDestination
        }
    }
    @discardableResult public static func copy(_ source: URL, to directory: URL) throws -> URL {
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        try validateTransfer(source, destination: destination)
        try fm.copyItem(at: source, to: destination)
        return destination
    }
    @discardableResult public static func move(_ source: URL, to directory: URL) throws -> URL {
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        try validateTransfer(source, destination: destination)
        try fm.moveItem(at: source, to: destination)
        FileUndoRecording.capture?.record(current: destination, original: source)
        return destination
    }
    @discardableResult public static func duplicate(_ source: URL) throws -> URL {
        let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        let hasExtension = values.isDirectory != true || values.isPackage == true
        let ext = hasExtension ? source.pathExtension : ""
        let base = ext.isEmpty ? source.lastPathComponent : source.deletingPathExtension().lastPathComponent
        let directory = source.deletingLastPathComponent()
        for index in 1...10000 {
            let suffix = index == 1 ? " 副本" : " 副本 \(index)"
            let target = directory.appendingPathComponent(base + suffix + (ext.isEmpty ? "" : "." + ext))
            if !exists(target) { try fm.copyItem(at: source, to: target); return target }
        }
        throw FileOperationError.collision(source)
    }
    @discardableResult public static func rename(_ source: URL, to name: String) throws -> URL {
        try validateName(name)
        let target = source.deletingLastPathComponent().appendingPathComponent(name)
        if target == source { return source }
        try moveWithoutOverwriting(source, to: target)
        FileUndoRecording.capture?.record(current: target, original: source)
        return target
    }
    private static func isCaseOnlyAlias(_ source: URL, _ target: URL) -> Bool {
        let oldName = source.lastPathComponent, newName = target.lastPathComponent
        guard oldName != newName,
              oldName.compare(newName, options: [.caseInsensitive]) == .orderedSame,
              source.deletingLastPathComponent().standardizedFileURL == target.deletingLastPathComponent().standardizedFileURL,
              FileIdentity.sameObject(source, target),
              let names = try? fm.contentsOfDirectory(atPath: source.deletingLastPathComponent().path) else { return false }
        // On a case-sensitive volume, two differently cased hard-link directory entries may
        // share an inode. That is a real collision, not a spelling change of one directory entry.
        return !names.contains(newName)
    }
    private static func requireRenameDestination(_ source: URL, _ target: URL) throws {
        if exists(target) && !isCaseOnlyAlias(source, target) { throw FileOperationError.collision(target) }
    }
    private static func moveWithoutOverwriting(_ source: URL, to target: URL) throws {
        if exists(target) {
            guard isCaseOnlyAlias(source, target) else { throw FileOperationError.collision(target) }
            // FileManager rejects case-only aliases as existing destinations. Use two non-
            // overwriting moves, keeping the original object and a recoverable rollback path.
            let temporary = source.deletingLastPathComponent().appendingPathComponent(".PaneFlow-rename-" + UUID().uuidString)
            try requireAbsent(temporary)
            try fm.moveItem(at: source, to: temporary)
            do {
                try requireAbsent(target)
                try fm.moveItem(at: temporary, to: target)
            } catch {
                let originalError = error
                do { try requireAbsent(source); try fm.moveItem(at: temporary, to: source) }
                catch { throw FileOperationError.batchFailed(originalError.localizedDescription + "；恢复原名称失败，文件保留在：" + temporary.path) }
                throw originalError
            }
        } else {
            try fm.moveItem(at: source, to: target)
        }
    }
    /// Undo may move across directories, or reverse a case-only rename in the same directory.
    static func restoreMovedItem(from source: URL, to target: URL, identity: FileIdentity) throws {
        guard identity.matches(source) else { throw FileOperationError.undoItemChanged(source) }
        try moveWithoutOverwriting(source, to: target)
    }
    @discardableResult public static func createFolder(in directory: URL, name: String = "新建文件夹") throws -> URL {
        try validateName(name)
        let target = directory.appendingPathComponent(name, isDirectory: true)
        try requireAbsent(target)
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        return target
    }
    @discardableResult public static func createFile(in directory: URL, name: String = "新建文本.txt") throws -> URL {
        try validateName(name)
        let target = directory.appendingPathComponent(name)
        try requireAbsent(target)
        // O_EXCL prevents races from overwriting a file created after the preflight.
        try Data().write(to: target, options: .withoutOverwriting)
        return target
    }
    @discardableResult public static func trash(_ source: URL) throws -> URL {
        var result: NSURL?
        try fm.trashItem(at: source, resultingItemURL: &result)
        guard let result else { throw FileOperationError.trashLocationUnavailable }
        FileUndoRecording.capture?.record(current: result as URL, original: source)
        return result as URL
    }
    public static func setTags(_ tags: [String], for source: URL) throws {
        let names = Array(Set(tags.filter { !$0.isEmpty })).sorted()
        // URLResourceValues.tagNames' Swift setter was introduced in macOS 26;
        // the NSURL resource setter supports the application's macOS 13 baseline.
        try (source as NSURL).setResourceValue(names, forKey: .tagNamesKey)
    }
    public static func batchRenamePlan(_ sources: [URL], find: String = "", replace: String = "",
                                       prefix: String = "", suffix: String = "") throws -> [RenameItem] {
        guard !sources.isEmpty else { throw FileOperationError.noItems }
        let plan = try sources.map { source -> RenameItem in
            let original = source.lastPathComponent
            let replaced = find.isEmpty ? original : original.replacingOccurrences(of: find, with: replace)
            let name = prefix + replaced + suffix
            try validateName(name)
            return RenameItem(source: source, destination: source.deletingLastPathComponent().appendingPathComponent(name))
        }
        try validateRenamePlan(plan)
        return plan
    }
    public static func validateRenamePlan(_ plan: [RenameItem]) throws {
        var targets = Set<String>(), sources = Set<String>()
        for item in plan {
            try validateName(item.destination.lastPathComponent)
            guard item.source.deletingLastPathComponent() == item.destination.deletingLastPathComponent() else {
                throw FileOperationError.batchFailed("重命名必须在同一文件夹中进行。")
            }
            guard sources.insert(item.source.standardizedFileURL.path).inserted else {
                throw FileOperationError.batchFailed("源文件重复。")
            }
            // Conservative case-folded collision check also works safely on case-insensitive APFS.
            let target = item.destination.standardizedFileURL.path.precomposedStringWithCanonicalMapping.lowercased()
            guard targets.insert(target).inserted else { throw FileOperationError.collision(item.destination) }
            if item.source != item.destination { try requireRenameDestination(item.source, item.destination) }
        }
    }
    public static func applyRename(_ plan: [RenameItem]) throws {
        try validateRenamePlan(plan)
        var completed: [RenameItem] = []
        do {
            for item in plan where item.source != item.destination {
                try moveWithoutOverwriting(item.source, to: item.destination)
                FileUndoRecording.capture?.record(current: item.destination, original: item.source)
                completed.append(item)
            }
        } catch {
            var failures: [String] = []
            for item in completed.reversed() {
                do { try moveWithoutOverwriting(item.destination, to: item.source) }
                catch { failures.append(item.destination.path + ": " + error.localizedDescription) }
            }
            let rollback = failures.isEmpty ? "已回滚本次已完成的重命名。" : "部分回滚失败：" + failures.joined(separator: "；")
            throw FileOperationError.batchFailed(error.localizedDescription + " " + rollback)
        }
    }

    public static func sha256(_ source: URL) async throws -> String {
        let worker = Task.detached(priority: .utility) { () throws -> String in
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            var hasher = SHA256()
            while true {
                try Task.checkCancellation()
                let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            try Task.checkCancellation()
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    public static func createZIP(_ sources: [URL], at destination: URL) async throws {
        guard !sources.isEmpty else { throw FileOperationError.noItems }
        let worker = Task.detached(priority: .utility) {
            try requireAbsent(destination)
            let staging = fm.temporaryDirectory.appendingPathComponent("PaneFlow-ZIP-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: staging) }
            let payload = staging.appendingPathComponent("Files", isDirectory: true)
            try fm.createDirectory(at: payload, withIntermediateDirectories: false)
            for source in sources {
                try Task.checkCancellation()
                try copy(source, to: payload)
            }
            let archive = staging.appendingPathComponent("archive.zip")
            let errorURL = staging.appendingPathComponent("stderr.txt")
            try Data().write(to: errorURL)
            let errorHandle = try FileHandle(forWritingTo: errorURL)
            defer { try? errorHandle.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", "--sequesterRsrc", payload.path, archive.path]
            process.standardError = errorHandle
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            // Poll on this utility task so cancellation terminates our child process.
            while process.isRunning {
                if Task.isCancelled { process.terminate(); process.waitUntilExit(); throw CancellationError() }
                do { try await Task.sleep(nanoseconds: 40_000_000) }
                catch { if process.isRunning { process.terminate() }; process.waitUntilExit(); throw error }
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let errorData = try Data(contentsOf: errorURL)
                throw FileOperationError.archiveFailed(String(decoding: errorData.prefix(8192), as: UTF8.self))
            }
            try Task.checkCancellation()
            try requireAbsent(destination)
            try fm.moveItem(at: archive, to: destination)
        }
        try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }
}

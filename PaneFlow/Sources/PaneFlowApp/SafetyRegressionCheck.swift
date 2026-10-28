import AppKit
import PaneFlowCore

/// File-identity and rename regressions, selected only by the explicit smoke-test entry point.
@MainActor enum SafetyRegressionCheck {
    static func run(_ originalController: FileWindow, fixture: URL, check: (Bool, String) -> Void) async throws {
        guard SmokeCheck.output != nil else { return }
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("文件安全回归", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        func directory(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true); return url
        }
        func file(_ directory: URL, _ name: String, _ content: String = "original") throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data(content.utf8).write(to: url); return url
        }
        func checkSafety(_ value: Bool, _ label: String) { check(value, "safety regression: " + label) }
        func finished(_ controller: FileWindow) async -> Bool {
            for _ in 0..<600 {
                if !controller.isWorking { return true }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return !controller.isWorking
        }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let priorSession = SmokeCheck.preferences.object(forKey: "session.v1")
        let controller = FileWindow(clipboard: FileClipboard(pasteboard: pasteboard))
        var controllerClosed = false
        controller.taskErrorHandler = { _, _ in }
        defer {
            controller.undoStack.removeAll(); if !controllerClosed { controller.window?.close() }
            if let priorSession { SmokeCheck.preferences.set(priorSession, forKey: "session.v1") }
            else { SmokeCheck.preferences.removeObject(forKey: "session.v1") }
            originalController.window?.makeKeyAndOrderFront(nil)
        }
        controller.state = SessionState(workspaces: [WorkspaceState(name: "文件安全回归", layout: 0, paths: [root.path])], selected: 0, favorites: [], stash: [])
        controller.buildWorkspace()

        let source = try directory("替换保护/source"), destination = try directory("替换保护/destination")
        let original = try file(source, "item.txt")
        checkSafety(controller.transfer([original], to: destination, move: true), "move accepted before replacement scenario")
        checkSafety(await finished(controller), "move finishes before its target is externally replaced")
        let moved = destination.appendingPathComponent(original.lastPathComponent)
        try fm.removeItem(at: moved); try Data("unrelated replacement".utf8).write(to: moved)
        for attempt in 1...2 {
            controller.undoFile(nil)
            checkSafety(await finished(controller), "replacement undo attempt \(attempt) finishes")
            checkSafety(controller.lastTaskError != nil && !fm.fileExists(atPath: original.path)
                        && (try? String(contentsOf: moved)) == "unrelated replacement",
                        "replacement is never moved into the original location on attempt \(attempt)")
        }
        checkSafety(controller.undoStack.count == 1, "failed undo retains its original identity rather than learning the replacement")
        controller.undoStack.removeAll()

        let partialSource = try directory("部分撤销/source"), partialDestination = try directory("部分撤销/destination")
        let first = try file(partialSource, "first.txt"), second = try file(partialSource, "second.txt")
        _ = controller.transfer([first, second], to: partialDestination, move: true)
        checkSafety(await finished(controller), "batch move completes before partial undo")
        _ = try file(partialSource, first.lastPathComponent, "original-path collision")
        controller.undoFile(nil)
        checkSafety(await finished(controller), "partial undo completes with original path collision")
        checkSafety(fm.fileExists(atPath: second.path) && controller.undoStack.last?.count == 1,
                    "completed undo items are consumed and only the blocked item remains")
        try fm.removeItem(at: first)
        let firstMoved = partialDestination.appendingPathComponent(first.lastPathComponent)
        try fm.removeItem(at: firstMoved); try Data("replacement after partial undo".utf8).write(to: firstMoved)
        controller.undoFile(nil)
        checkSafety(await finished(controller), "retry of partial undo completes")
        checkSafety(controller.lastTaskError != nil && !fm.fileExists(atPath: first.path)
                    && (try? String(contentsOf: firstMoved)) == "replacement after partial undo",
                    "partial undo retry preserves the initially captured object identity")
        controller.undoStack.removeAll()

        let captureSource = try directory("批处理中替换/source"), captureDestination = try directory("批处理中替换/destination")
        let capturedOriginal = try file(captureSource, "captured.txt")
        controller.mutate("批处理中替换回归") {
            let target = try FileOperations.move(capturedOriginal, to: captureDestination)
            try fm.removeItem(at: target)
            try Data("replacement before batch completion".utf8).write(to: target)
            return [(target, capturedOriginal)]
        }
        checkSafety(await finished(controller), "operation with an external replacement before completion finishes")
        controller.undoFile(nil)
        checkSafety(await finished(controller), "undo after in-batch replacement finishes")
        checkSafety(controller.lastTaskError != nil && !fm.fileExists(atPath: capturedOriginal.path),
                    "undo captures per-item identity during the operation rather than after the batch")
        controller.undoStack.removeAll()

        let folderSource = try directory("目录修改/source"), folderDestination = try directory("目录修改/destination")
        let folder = folderSource.appendingPathComponent("folder", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = controller.transfer([folder], to: folderDestination, move: true)
        checkSafety(await finished(controller), "directory move completes")
        _ = try file(folderDestination.appendingPathComponent("folder"), "new-child.txt", "new child")
        controller.undoFile(nil)
        checkSafety(await finished(controller), "directory undo after child edit completes")
        checkSafety(controller.lastTaskError == nil && fm.fileExists(atPath: folder.appendingPathComponent("new-child.txt").path),
                    "directory identity survives added children and normal undo still works")

        let largeSource = try directory("大任务/source"), largeDestination = try directory("大任务/destination")
        let largeItems = try (0...FileUndoCapture.maximumItems).map { try file(largeSource, "item-\($0).txt") }
        _ = controller.transfer(largeItems, to: largeDestination, move: true)
        checkSafety(await finished(controller), "large move finishes without exhausting identity descriptors")
        let movedLargeCount = try fm.contentsOfDirectory(atPath: largeDestination.path).count
        checkSafety(controller.lastTaskError == nil && controller.undoStack.isEmpty && movedLargeCount == largeItems.count,
                    "oversized operations complete without unsafe or incomplete undo records")
        checkSafety(controller.footer.stringValue.contains("未记录撤销"), "oversized operation makes its undo limitation visible in the footer")

        let other = FileWindow(clipboard: FileClipboard(pasteboard: pasteboard))
        other.taskErrorHandler = { _, _ in }
        defer { other.undoStack.removeAll(); other.window?.close() }
        other.state = SessionState(workspaces: [WorkspaceState(name: "新窗口资源回归", layout: 0, paths: [root.path])], selected: 0, favorites: [], stash: [])
        other.buildWorkspace()
        let registry = NSApp.delegate as? AppDelegate
        let priorControllers = registry?.controllers
        registry?.controllers = [controller, other]
        defer { if let priorControllers { registry?.controllers = priorControllers } }
        let history = try directory("历史预算")
        for index in 0..<FileUndoCapture.maximumItems {
            let moved = try file(history, "moved-\(index).txt")
            controller.recordUndo([(moved, history.appendingPathComponent("original-\(index).txt"))])
        }
        let latest = try file(source, "latest.txt")
        _ = other.transfer([latest], to: destination, move: true)
        checkSafety(await finished(other), "new window operation finishes with a full older history")
        checkSafety(other.lastTaskError == nil && other.undoStack.count == 1, "new operations retain undo even when older windows have filled the history budget")
        weak var oldIdentity = controller.undoStack.first?.first?.identity
        controller.window?.close(); controllerClosed = true
        checkSafety(controller.undoStack.isEmpty && oldIdentity == nil, "closing a retained window releases its pinned undo identities")
        other.undoFile(nil)
        checkSafety(await finished(other), "new window undo completes after old window closes")
        checkSafety(other.lastTaskError == nil && fm.fileExists(atPath: latest.path), "resource eviction does not break the latest window's undo")
    }
}

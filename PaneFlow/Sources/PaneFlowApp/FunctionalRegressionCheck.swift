import AppKit
import Darwin
import Quartz
import PaneFlowCore

/// Exercises real controllers against generated files, only from the explicit smoke-test entry point.
@MainActor enum FunctionalRegressionCheck {
    static func run(_ controller: FileWindow, fixture: URL, check: (Bool, String) -> Void) async throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("功能回归", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let directories = try ["A", "B", "C", "D"].map { name -> URL in
            let directory = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
        func pane(_ paths: [URL], selected: Int = 0, mode: Int = 0) -> BrowserPane {
            let pane = BrowserPane(url: paths[0], tabs: paths.map { PaneTabState(path: $0.path, mode: mode) }, selectedTab: selected)
            _ = pane.view
            return pane
        }
        let inserted = pane(Array(directories.prefix(3)), selected: 2)
        inserted.newTab(directories[3], at: 1)
        check(inserted.tabSnapshot().map(\.path) == [directories[0], directories[3], directories[1], directories[2]].map(\.path), "regression: inserting before active tab preserves every directory")
        let duplicated = pane(Array(directories.prefix(3)), selected: 2)
        duplicated.duplicateTab(0)
        check(duplicated.tabSnapshot().map(\.path) == [directories[0], directories[0], directories[1], directories[2]].map(\.path), "regression: duplicating inactive tab preserves its neighbours")
        let kept = pane(Array(directories.prefix(2)), selected: 1)
        kept.closeOtherTabs(keeping: 0)
        check(kept.tabs.count == 1 && kept.currentURL == directories[0], "regression: close other tabs keeps requested inactive directory")
        let closedRight = pane(Array(directories.prefix(3)), selected: 2)
        closedRight.closeTabsToRight(of: 0)
        check(closedRight.tabs.count == 1 && closedRight.currentURL == directories[0], "regression: closing active tabs to the right restores surviving directory")

        // Read-only observation: this check must never replace the user's clipboard content.
        let clipboardChange = NSPasteboard.general.changeCount
        kept.focusPath()
        check(NSPasteboard.general.changeCount == clipboardChange, "regression: focusing address field leaves system clipboard unchanged")
        _ = kept.enterDirectoryPath(directories[1].path)
        check(NSPasteboard.general.changeCount == clipboardChange, "regression: entering destination path leaves system clipboard unchanged")

        let taggedURL = directories[0].appendingPathComponent("tagged.txt")
        try Data("tagged regression fixture".utf8).write(to: taggedURL)
        let tag = "PaneFlow-smoke-regression-" + UUID().uuidString
        try FileOperations.setTags([tag], for: taggedURL)
        let tagged = pane([directories[0]])
        _ = await waitUntil { containsLocation(tagged.diagnosticURLs, taggedURL) }
        tagged.showTag(tag)
        check(await waitUntil { tagged.selectedTag == tag && containsLocation(tagged.diagnosticURLs, taggedURL) }, "regression: tag fixture appears before removal")
        tagged.newTab(directories[1]); tagged.selectTab(0)
        check(tagged.selectedTag == tag, "regression: switching tabs restores tag query")
        tagged.selectTab(0)
        check(tagged.selectedTag == tag, "regression: clicking selected tag tab preserves query")
        let encodedTabs = try JSONEncoder().encode(tagged.tabSnapshot())
        let restoredTabs = try JSONDecoder().decode([PaneTabState].self, from: encodedTabs)
        let restored = BrowserPane(url: directories[0], tabs: restoredTabs)
        _ = restored.view
        check(await waitUntil { restored.selectedTag == tag && containsLocation(restored.diagnosticURLs, taggedURL) }, "regression: tag query survives session encode and restore")
        let legacyTab = Data("{\"path\":\"/tmp\",\"history\":[],\"forward\":[],\"mode\":0}".utf8)
        check((try? JSONDecoder().decode(PaneTabState.self, from: legacyTab))?.tag == nil, "regression: tabs saved before tag support still decode")
        if let live = controller.active {
            controller.state.customTags = (controller.state.customTags ?? []) + [tag]
            controller.rebuildSidebar()
            live.navigate(directories[0]); live.showTag(tag)
            live.newTab(directories[1]); live.selectTab(0)
            check(controller.sidebar.diagnosticSelectedTag == tag, "regression: returning to tag tab preserves sidebar highlight")
            live.closeOtherTabs(keeping: 0); live.navigate(fixture)
        }
        try FileOperations.setTags([], for: taggedURL)
        tagged.refresh(); restored.refresh()
        check(await waitUntil { !containsLocation(tagged.diagnosticURLs, taggedURL) }, "regression: refresh removes file whose tag was removed")
        try await Task.sleep(nanoseconds: 600_000_000)
        check(!containsLocation(tagged.diagnosticURLs, taggedURL), "regression: asynchronous query cannot resurrect removed tag result")
        try FileOperations.setTags([tag], for: taggedURL)
        tagged.refresh()
        check(await waitUntil { containsLocation(tagged.diagnosticURLs, taggedURL) }, "regression: fresh tag can reappear after removal")
        try fm.removeItem(at: taggedURL)
        tagged.refresh()
        check(await waitUntil { !containsLocation(tagged.diagnosticURLs, taggedURL) }, "regression: refresh removes deleted file from tag results")
        tagged.stopTagSearch(); restored.stopTagSearch()

        let contentURL = directories[2].appendingPathComponent("content.txt")
        try Data("restored view fixture".utf8).write(to: contentURL)
        for mode in [1, 3] {
            let restoredView = pane([directories[2]], mode: mode)
            check(await waitUntil { containsLocation(restoredView.diagnosticURLs, contentURL) }, "regression: restored view mode \(mode) loads directory contents")
        }
        for closeWindowFirst in [true, false] {
            let gallery = pane([directories[2]], mode: 3)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = gallery.view
            _ = await waitUntil { containsLocation(gallery.diagnosticURLs, contentURL) }
            gallery.selectAllFiles()
            func hasPreviewItem(_ view: NSView) -> Bool {
                if let preview = view as? QLPreviewView { return preview.previewItem != nil }
                return view.subviews.contains { hasPreviewItem($0) }
            }
            check(await waitUntil { hasPreviewItem(gallery.view) }, "regression: gallery attaches a live preview before teardown")
            if closeWindowFirst { window.close() }
            else { window.contentView = NSView() }
            gallery.setDiagnosticView(0)
            check(containsLocation(gallery.diagnosticURLs, contentURL), "regression: gallery preview safely closes after \(closeWindowFirst ? "window close" : "workspace removal")")
            window.contentView = nil
            if !closeWindowFirst { window.close() }
        }

        let small = directories[3].appendingPathComponent("z-small.txt")
        let large = directories[3].appendingPathComponent("a-large.txt")
        try Data("s".utf8).write(to: small)
        try Data(repeating: 65, count: 40).write(to: large)
        let columns = pane([directories[3]], mode: 2)
        let sizeMenu = NSMenuItem(); sizeMenu.representedObject = FileSort.size.rawValue
        columns.perform(NSSelectorFromString("sortByMenu:"), with: sizeMenu)
        check(await waitUntil { locations(columns.diagnosticURLs) == locations([small, large]) }, "regression: column view applies size ascending sort")
        columns.perform(NSSelectorFromString("setSortDescending"))
        check(await waitUntil { locations(columns.diagnosticURLs) == locations([large, small]) }, "regression: column view applies descending sort")
        columns.refresh()
        check(await waitUntil { locations(columns.diagnosticURLs) == locations([large, small]) }, "regression: column refresh preserves selected sorting")
        columns.setFilter("small")
        check(await waitUntil { locations(columns.diagnosticURLs) == locations([small]) }, "regression: column view filters displayed files")
        columns.refresh()
        check(await waitUntil { locations(columns.diagnosticURLs) == locations([small]) }, "regression: column refresh preserves filter")
        columns.newTab(directories[2]); columns.selectTab(0)
        check(await waitUntil { columns.filterText == "small" && locations(columns.diagnosticURLs) == locations([small]) }, "regression: column tab restore reapplies saved filter")

        let defaults = UserDefaults.standard
        let previousArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var staleArguments = previousArguments
        staleArguments["prefer.paneflow.default.folder"] = true
        defaults.setVolatileDomain(staleArguments, forName: UserDefaults.argumentDomain)
        let actualDefault = NSWorkspace.shared.urlForApplication(toOpen: .folder)
        let actualMatch = actualDefault.map {
            $0.resolvingSymlinksInPath().standardizedFileURL == Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
                || Bundle(url: $0)?.bundleIdentifier == Bundle.main.bundleIdentifier
        } ?? false
        check(DefaultFolderAppManager.isPaneFlowDefaultForFolders == actualMatch, "regression: stale preference cannot override actual system folder handler")
        defaults.setVolatileDomain(previousArguments, forName: UserDefaults.argumentDomain)

        try await checkFileTasks(controller, root: root, check: check)
    }

    private static func locations(_ urls: [URL]) -> [URL] {
        // Foundation directory enumeration expands /tmp to /private/tmp on this macOS release.
        urls.map { $0.resolvingSymlinksInPath().standardizedFileURL }
    }

    private static func containsLocation(_ urls: [URL], _ url: URL) -> Bool {
        locations(urls).contains(url.resolvingSymlinksInPath().standardizedFileURL)
    }

    static func waitUntil(attempts: Int = 100, _ predicate: () -> Bool) async -> Bool {
        for _ in 0..<attempts {
            if predicate() { return true }
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return false }
        }
        return predicate()
    }

    private static func checkFileTasks(_ controller: FileWindow, root: URL, check: (Bool, String) -> Void) async throws {
        let fm = FileManager.default
        func directory(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func file(_ directory: URL, _ name: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data("file-task regression".utf8).write(to: url)
            return url
        }
        let original = try file(root, "undo.txt")
        let moved = try FileOperations.rename(original, to: "undo-moved.txt")
        controller.undoStack = [[(moved, original)], [(moved, moved)]]
        controller.undoFile(nil)
        check(await waitUntil { !controller.isWorking }, "regression: undo completes after skipping legacy no-op record")
        check(fm.fileExists(atPath: original.path) && !fm.fileExists(atPath: moved.path) && controller.undoStack.isEmpty, "regression: no-op record cannot block preceding valid undo")
        controller.mutate("无变化重命名回归") {
            let result = try FileOperations.rename(original, to: original.lastPathComponent)
            return [(result, original)]
        }
        _ = await waitUntil { !controller.isWorking }
        check(controller.lastTaskError == nil && controller.undoStack.isEmpty, "regression: no-op rename does not create undo entry")
        controller.mutate("无匹配批量重命名回归") {
            let plan = try FileOperations.batchRenamePlan([original], find: "not-present-", replace: "new-")
            try FileOperations.applyRename(plan)
            return plan.map { ($0.destination, $0.source) }
        }
        _ = await waitUntil { !controller.isWorking }
        check(controller.lastTaskError == nil && controller.undoStack.isEmpty, "regression: no-match batch rename does not create undo entry")

        let clipboard = FileClipboard(pasteboard: .withUniqueName())
        defer { clipboard.pasteboard.releaseGlobally() }
        let sourceWindow = FileWindow(clipboard: clipboard)
        let destinationWindow = FileWindow(clipboard: clipboard)
        let appDelegate = NSApp.delegate as? AppDelegate
        appDelegate?.controllers.append(contentsOf: [sourceWindow, destinationWindow])
        defer { appDelegate?.controllers.removeAll { $0 === sourceWindow || $0 === destinationWindow } }
        var taskErrors: [String] = []
        let previousErrorHandler = controller.taskErrorHandler
        controller.taskErrorHandler = { title, error in taskErrors.append(title + ": " + error.localizedDescription) }
        defer { controller.taskErrorHandler = previousErrorHandler }
        for window in [sourceWindow, destinationWindow] {
            window.taskErrorHandler = { title, error in taskErrors.append(title + ": " + error.localizedDescription) }
            window.state = SessionState(workspaces: [WorkspaceState(name: "文件任务回归", layout: 0, paths: [root.path])], selected: 0, favorites: [], stash: [])
            window.buildWorkspace()
        }
        defer { sourceWindow.window?.close(); destinationWindow.window?.close() }
        func cut(_ urls: [URL]) async {
            sourceWindow.active?.navigate(urls[0].deletingLastPathComponent())
            _ = await waitUntil { Set(locations(sourceWindow.active?.diagnosticURLs ?? [])) == Set(locations(urls)) }
            sourceWindow.active?.selectAllFiles(); sourceWindow.cut(nil)
        }
        func paste(to directory: URL) async {
            destinationWindow.active?.navigate(directory)
            destinationWindow.paste(nil)
            _ = await waitUntil { !destinationWindow.isWorking }
        }

        let source = try directory("跨窗口来源"), destination = try directory("跨窗口目标")
        let sourceFile = try file(source, "cross-window.txt")
        await cut([sourceFile]); await paste(to: destination)
        check(!fm.fileExists(atPath: sourceFile.path) && fm.fileExists(atPath: destination.appendingPathComponent(sourceFile.lastPathComponent).path), "regression: cutting in one window and pasting in another moves file")
        check(clipboard.snapshot(forceMove: false).urls.isEmpty, "regression: successful cut paste consumes moved sources")

        let retrySource = try directory("失败重试来源"), retryDestination = try directory("失败重试目标")
        let retry = try file(retrySource, "collision.txt")
        let collision = try file(retryDestination, "collision.txt")
        await cut([retry]); await paste(to: retryDestination)
        check(destinationWindow.lastTaskError != nil && fm.fileExists(atPath: retry.path) && clipboard.snapshot(forceMove: false).move, "regression: collision leaves source and pending cut intact")
        try fm.removeItem(at: collision)
        await paste(to: retryDestination)
        check(destinationWindow.lastTaskError == nil && !fm.fileExists(atPath: retry.path), "regression: retry after collision still moves rather than copies")

        let busySource = try directory("任务拒绝来源"), busyDestination = try directory("任务拒绝目标")
        let busy = try file(busySource, "busy.txt")
        await cut([busy]); destinationWindow.active?.navigate(busyDestination)
        destinationWindow.isWorking = true; destinationWindow.paste(nil); destinationWindow.isWorking = false
        check(clipboard.snapshot(forceMove: false).move && fm.fileExists(atPath: busy.path), "regression: rejected paste preserves pending cut")
        await paste(to: busyDestination)
        check(!fm.fileExists(atPath: busy.path) && destinationWindow.lastTaskError == nil, "regression: paste after task rejection still moves")

        let partialSource = try directory("部分成功来源"), partialDestination = try directory("部分成功目标")
        let first = try file(partialSource, "a.txt"), last = try file(partialSource, "z.txt")
        let lastCollision = try file(partialDestination, "z.txt")
        await cut([first, last]); await paste(to: partialDestination)
        let pending = clipboard.snapshot(forceMove: false)
        check(!fm.fileExists(atPath: first.path) && fm.fileExists(atPath: last.path) && pending.move && locations(pending.urls) == locations([last]), "regression: partial move keeps only unfinished source on clipboard")
        try fm.removeItem(at: lastCollision)
        await paste(to: partialDestination)
        check(destinationWindow.lastTaskError == nil && !fm.fileExists(atPath: last.path) && clipboard.snapshot(forceMove: false).urls.isEmpty, "regression: partial move can finish without retrying moved source")

        let racingSource = try directory("剪贴板更新来源"), racingDestination = try directory("剪贴板更新目标")
        let racing = try file(racingSource, "moving.txt"), replacement = try file(root, "new-copy.txt")
        await cut([racing]); destinationWindow.active?.navigate(racingDestination)
        destinationWindow.paste(nil)
        clipboard.write([replacement], cut: false)
        _ = await waitUntil { !destinationWindow.isWorking }
        let newCopy = clipboard.snapshot(forceMove: false)
        check(!fm.fileExists(atPath: racing.path) && locations(newCopy.urls) == locations([replacement]) && !newCopy.move, "regression: finishing move preserves a newer clipboard selection")

        let tagDirectory = try directory("标签重命名范围")
        let nestedDirectory = tagDirectory.appendingPathComponent("nested", isDirectory: true)
        try fm.createDirectory(at: nestedDirectory, withIntermediateDirectories: true)
        let tagged = try file(tagDirectory, "tagged.txt"), nested = try file(nestedDirectory, "nested.txt")
        let oldTag = "PaneFlow-smoke-old-" + UUID().uuidString, newTag = "PaneFlow-smoke-new-" + UUID().uuidString
        for url in [tagged, nested] { try FileOperations.setTags([oldTag, "保留标签"], for: url) }
        destinationWindow.state.customTags = [oldTag]
        sourceWindow.state.customTags = [oldTag]
        sourceWindow.active?.navigate(tagDirectory)
        sourceWindow.active?.showTag(oldTag)
        sourceWindow.active?.newTab(root)
        sourceWindow.state.workspaces.append(WorkspaceState(name: "未打开工作区", layout: 0, paths: [tagDirectory.path], paneTabs: [[PaneTabState(path: tagDirectory.path, tag: oldTag)]]))
        TagColorHelper.recordFinderColorCode(6, for: oldTag)
        TagColorHelper.recordFinderColorCode(4, for: newTag)
        destinationWindow.renameTag(oldTag, to: newTag, searchScopes: [tagDirectory])
        check(await waitUntil { !destinationWindow.isWorking }, "regression: background tag rename completes")
        for url in [tagged, nested] {
            let fresh = URL(fileURLWithPath: url.path)
            let tags = try fresh.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
            check(tags.contains(newTag) && !tags.contains(oldTag) && tags.contains("保留标签"), "regression: tag rename updates file metadata and preserves other tags (\(url.lastPathComponent))")
        }
        check(destinationWindow.lastTaskError == nil && destinationWindow.state.customTags?.contains(newTag) == true, "regression: sidebar changes after successful tag update")
        check(sourceWindow.state.customTags?.contains(newTag) == true && sourceWindow.state.customTags?.contains(oldTag) != true, "regression: tag rename synchronizes other window sidebar")
        check(sourceWindow.active?.tabs.first?.tag == newTag, "regression: tag rename updates inactive tab in another window")
        check(sourceWindow.state.workspaces.last?.paneTabs?.first?.first?.tag == newTag, "regression: tag rename updates inactive workspace reference")
        check(TagColorHelper.finderColorCode(for: newTag) == 4, "regression: merging tags preserves destination sidebar color")
        let missingScope = tagDirectory.appendingPathComponent("missing", isDirectory: true)
        destinationWindow.state.customTags = [oldTag]
        destinationWindow.state.removedTags = []
        destinationWindow.renameTag(oldTag, to: newTag, searchScopes: [missingScope])
        _ = await waitUntil { !destinationWindow.isWorking }
        check(destinationWindow.lastTaskError != nil && destinationWindow.state.customTags?.contains(oldTag) == true && destinationWindow.state.removedTags?.contains(oldTag) != true, "regression: failed tag rename retains old sidebar entry")

        let partialTags = try directory("标签部分失败")
        let writable = try file(partialTags, "a-writable.txt"), locked = try file(partialTags, "z-locked.txt")
        let partialOld = "PaneFlow-smoke-partial-old-" + UUID().uuidString
        let partialNew = "PaneFlow-smoke-partial-new-" + UUID().uuidString
        for url in [writable, locked] { try FileOperations.setTags([partialOld], for: url) }
        try fm.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
        destinationWindow.state.customTags = [partialOld]; destinationWindow.state.removedTags = []
        destinationWindow.renameTag(partialOld, to: partialNew, searchScopes: [partialTags])
        _ = await waitUntil { !destinationWindow.isWorking }
        let goodTags = try URL(fileURLWithPath: writable.path).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
        let lockedTags = try URL(fileURLWithPath: locked.path).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
        let partialSidebar = destinationWindow.state.customTags ?? []
        check(goodTags.contains(partialNew) && lockedTags.contains(partialOld) && destinationWindow.lastTaskError != nil, "regression: partial tag rename reports failure while preserving successful changes")
        check(partialSidebar.contains(partialOld) && partialSidebar.contains(partialNew) && destinationWindow.state.removedTags?.contains(partialOld) != true, "regression: partial tag rename retains both sidebar entries for retry")
        try fm.setAttributes([.immutable: false], ofItemAtPath: locked.path)
        destinationWindow.renameTag(partialOld, to: partialNew, searchScopes: [partialTags])
        _ = await waitUntil { !destinationWindow.isWorking }
        let retriedTags = try URL(fileURLWithPath: locked.path).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
        check(destinationWindow.lastTaskError == nil && retriedTags.contains(partialNew), "regression: partial tag rename can retry remaining file")

        let colorFile = try file(tagDirectory, "colored.txt")
        func writeRawTags(_ raw: [String]) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: raw, format: .binary, options: 0)
            let result = data.withUnsafeBytes { setxattr(colorFile.path, "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
            guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
        func readRawTags() throws -> [String] {
            let length = getxattr(colorFile.path, "com.apple.metadata:_kMDItemUserTags", nil, 0, 0, XATTR_NOFOLLOW)
            guard length > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            var data = Data(count: length)
            let count = data.withUnsafeMutableBytes { getxattr(colorFile.path, "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, length, 0, XATTR_NOFOLLOW) }
            guard count >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            data.count = count
            return try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String] ?? []
        }
        try writeRawTags([oldTag + "\n6", "Other\n0"])
        try TagColorHelper.renameTag(oldTag, to: newTag, on: colorFile)
        check(Set(try readRawTags()) == Set([newTag + "\n6", "Other\n0"]), "regression: tag rename preserves Finder color and unrelated tag")
        try writeRawTags([oldTag + "\n6", newTag + "\n4", "Other\n0"])
        try TagColorHelper.renameTag(oldTag, to: newTag, on: colorFile)
        check(Set(try readRawTags()) == Set([newTag + "\n4", "Other\n0"]), "regression: merging tags retains destination color without duplicate")

        // Exercise the actual default UI path as well as the deterministic scoped filesystem fallback.
        if let directory = controller.active?.currentURL {
            let globalFile = try file(directory, "global-tag-rename.txt")
            let globalOld = "PaneFlow-smoke-global-old-" + UUID().uuidString
            let globalNew = "PaneFlow-smoke-global-new-" + UUID().uuidString
            try FileOperations.setTags([globalOld], for: globalFile)
            controller.renameTag(globalOld, to: globalNew)
            check(await waitUntil(attempts: 500) { !controller.isWorking }, "regression: default Spotlight tag rename path finishes")
            let tags = try URL(fileURLWithPath: globalFile.path).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
            check(tags.contains(globalNew) && !tags.contains(globalOld), "regression: default tag rename updates unindexed item in open directory")
        }
        check(taskErrors.count >= 3, "regression: failed and rejected tasks report their errors")
    }
}

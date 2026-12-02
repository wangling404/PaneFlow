import AppKit
import PaneFlowCore

/// Checks integration targets without launching external applications or setting system defaults.
@MainActor enum IntegrationRegressionCheck {
    static func run(_ originalController: FileWindow, fixture: URL, check: (Bool, String) -> Void) async throws {
        guard SmokeCheck.output != nil else { return }
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("系统集成回归", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        func directory(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true); return url
        }
        func file(_ parent: URL, _ name: String) throws -> URL {
            let url = parent.appendingPathComponent(name)
            try Data("integration fixture".utf8).write(to: url); return url
        }
        func same(_ a: URL?, _ b: URL) -> Bool { a.map(DropPolicy.canonical) == DropPolicy.canonical(b) }
        func locations(_ urls: [URL]) -> Set<URL> { Set(urls.map(DropPolicy.canonical)) }
        func verify(_ passed: Bool, _ title: String) { check(passed, "system integration: " + title) }
        func tags(_ url: URL) throws -> [String] { try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? [] }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let priorSession = SmokeCheck.preferences.object(forKey: "session.v1")
        let controller = FileWindow(clipboard: FileClipboard(pasteboard: board))
        var taskErrors = [String]()
        controller.taskErrorHandler = { _, error in taskErrors.append(error.localizedDescription) }
        defer {
            controller.panes.forEach { $0.stopTagSearch() }
            controller.window?.close()
            if let priorSession { SmokeCheck.preferences.set(priorSession, forKey: "session.v1") }
            else { SmokeCheck.preferences.removeObject(forKey: "session.v1") }
            originalController.window?.makeKeyAndOrderFront(nil)
        }
        let origin = try directory("origin"), work = try directory("Documents/work")
        let documents = work.deletingLastPathComponent()
        let workTag = "PaneFlow-smoke-integration-work-" + UUID().uuidString
        try TagColorHelper.applyTagsWithFinderColors([workTag], to: work)
        controller.state = SessionState(workspaces: [WorkspaceState(name: "集成回归", layout: 0, paths: [origin.path])], selected: 0, favorites: [], stash: [])
        controller.buildWorkspace(); controller.showWindow(nil)
        guard let pane = controller.active else { verify(false, "active integration pane exists"); return }
        pane.showTag(workTag)
        verify(await waitUntil { locations(pane.diagnosticURLs) == locations([work]) }, "single tagged-folder result loads outside origin")
        pane.diagnosticSelect([])
        verify(same(pane.contextDirectoryURL, documents) && !same(pane.contextDirectoryURL, origin), "tag context resolves the containing Documents directory")
        let template = NSMenuItem(); template.representedObject = ("created-template.txt", "template")
        _ = pane.perform(NSSelectorFromString("createTemplateFile:"), with: template)
        let templateURL = documents.appendingPathComponent("created-template.txt")
        verify(fm.fileExists(atPath: templateURL.path) && !fm.fileExists(atPath: origin.appendingPathComponent("created-template.txt").path), "template creation writes the displayed folder, never old origin")
        try await Task.sleep(nanoseconds: 150_000_000)
        verify(controller.footer.stringValue.contains(templateURL.path), "template notice retains the actual path after tag refresh")
        controller.createItem(named: "new-folder", directory: true, in: pane)
        verify(await waitUntil { !controller.isWorking }, "folder creation task finishes")
        let createdFolder = documents.appendingPathComponent("new-folder")
        verify(fm.fileExists(atPath: createdFolder.path) && !fm.fileExists(atPath: origin.appendingPathComponent("new-folder").path), "new-folder command uses the tag context")
        controller.createItem(named: "new-file.txt", directory: false, in: pane)
        verify(await waitUntil { !controller.isWorking }, "file creation task finishes")
        let createdFile = documents.appendingPathComponent("new-file.txt")
        verify(fm.fileExists(atPath: createdFile.path) && !fm.fileExists(atPath: origin.appendingPathComponent("new-file.txt").path), "new-file command uses the tag context")
        verify(controller.footer.stringValue.contains(createdFile.path), "untagged creation reports its real location")
        _ = await waitUntil { locations(pane.diagnosticURLs) == locations([work]) }
        pane.diagnosticSelect([])
        controller.addFavorite(nil)
        verify(controller.state.favorites.contains(documents.path) && !controller.state.favorites.contains(origin.path), "favorite command uses the displayed folder")
        let blank = NSMenu(); pane.menuWillOpen(blank)
        let reveal = blank.items.first { $0.representedObject as? String == "revealCurrent" }
        let revealTargets = reveal?.submenu?.items.first?.representedObject as? [URL]
        verify(revealTargets.map(locations) == locations([documents]), "blank-area reveal submenu carries the displayed folder")
        board.clearContents(); board.writeObjects([templateURL as NSURL])
        pane.diagnosticSelect([work])
        let selectedFolderMenu = NSMenu(); pane.menuWillOpen(selectedFolderMenu)
        verify(selectedFolderMenu.items.first { $0.representedObject as? String == "pasteIntoSelectedFolder" }?.isEnabled == true,
               "tag results permit paste to an explicitly selected folder using the private clipboard")
        verify(selectedFolderMenu.items.first { $0.representedObject as? String == "movePasteIntoSelectedFolder" }?.isEnabled == true,
               "tag results permit move-paste to an explicitly selected folder")
        verify(selectedFolderMenu.items.first { $0.representedObject as? String == "paste" }?.isEnabled == false,
               "virtual current-directory paste stays disabled")
        pane.diagnosticSelect([])

        let elsewhere = try directory("Elsewhere/other")
        try TagColorHelper.applyTagsWithFinderColors([workTag], to: elsewhere)
        pane.refresh()
        verify(await waitUntil { locations(pane.diagnosticURLs) == locations([work, elsewhere]) }, "cross-directory tag results load")
        pane.diagnosticSelect([])
        verify(pane.contextDirectoryURL == nil, "mixed folders have no implicit write destination")
        let forbidden = NSMenuItem(); forbidden.representedObject = ("must-not-create.txt", "blocked")
        _ = pane.perform(NSSelectorFromString("createTemplateFile:"), with: forbidden)
        verify(!fm.fileExists(atPath: origin.appendingPathComponent("must-not-create.txt").path) && !fm.fileExists(atPath: documents.appendingPathComponent("must-not-create.txt").path), "ambiguous template creation is refused without writing")
        verify(controller.footer.stringValue.contains("先进入目标文件夹"), "ambiguous context gives actionable feedback")
        let ambiguous = NSMenu(); pane.menuWillOpen(ambiguous)
        verify(ambiguous.items.first { $0.representedObject as? String == "newFolder" }?.isEnabled == false, "new-folder menu is disabled for ambiguous tag results")
        let oldFavorites = controller.state.favorites
        controller.addFavorite(nil)
        verify(controller.state.favorites == oldFavorites, "ambiguous favorites do not fall back to the old folder")
        pane.showTag("PaneFlow-smoke-integration-empty-" + UUID().uuidString)
        verify(pane.contextDirectoryURL == nil, "empty tag results have no write destination")
        controller.createItem(named: "empty-must-not-create.txt", directory: false, in: pane)
        verify(!controller.isWorking && !fm.fileExists(atPath: origin.appendingPathComponent("empty-must-not-create.txt").path), "empty tag creation does not write to origin")
        pane.navigate(origin)
        verify(same(pane.contextDirectoryURL, origin), "normal directory context is unchanged")

        let hiddenRoot = try directory("hidden")
        let visibleFile = try file(hiddenRoot, "visible.txt"), dotFile = try file(hiddenRoot, ".dot.txt")
        let dotParent = try directory("hidden/.dot-parent"), nestedDot = try file(dotParent, "nested.txt")
        let flaggedFile = try file(hiddenRoot, "flagged.txt")
        let flaggedParent = try directory("hidden/flagged-parent"), nestedFlagged = try file(flaggedParent, "nested.txt")
        try (flaggedFile as NSURL).setResourceValue(true, forKey: .isHiddenKey)
        try (flaggedParent as NSURL).setResourceValue(true, forKey: .isHiddenKey)
        defer {
            try? (flaggedFile as NSURL).setResourceValue(false, forKey: .isHiddenKey)
            try? (flaggedParent as NSURL).setResourceValue(false, forKey: .isHiddenKey)
        }
        let hiddenTag = "PaneFlow-smoke-integration-hidden-" + UUID().uuidString
        let allHiddenFixtures = [visibleFile, dotFile, nestedDot, flaggedFile, nestedFlagged]
        for url in allHiddenFixtures { try TagColorHelper.applyTagsWithFinderColors([hiddenTag], to: url) }
        pane.navigate(hiddenRoot)
        if pane.hidden { pane.toggleHidden() }
        pane.showTag(hiddenTag)
        verify(await waitUntil { locations(pane.diagnosticURLs) == locations([visibleFile]) }, "tag cache excludes dot files, hidden flags and hidden ancestors")
        try await Task.sleep(nanoseconds: 200_000_000)
        verify(locations(pane.diagnosticURLs) == locations([visibleFile]), "asynchronous tag merge does not reintroduce hidden entries")
        pane.toggleHidden()
        verify(await waitUntil { locations(pane.diagnosticURLs) == locations(allHiddenFixtures) }, "show-hidden toggle reveals all tagged fixtures")
        pane.toggleHidden()
        verify(await waitUntil { locations(pane.diagnosticURLs) == locations([visibleFile]) }, "hiding again removes all hidden descendants")

        let writes = try directory("tag-writes"), good = try file(writes, "good.txt"), locked = try file(writes, "locked.txt")
        for url in [good, locked] { try TagColorHelper.applyTagsWithFinderColors(["保留"], to: url) }
        pane.navigate(writes)
        verify(await waitUntil { pane.diagnosticEntryCount == 2 }, "tag-write fixtures load")
        pane.diagnosticSelect([good, locked])
        try fm.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
        verify(clickTagButton(pane, tooltip: "添加「红色」标签"), "mixed-file red tag button exists")
        let addReport = pane.lastTagMutationReport
        verify(addReport?.attempted == 2 && addReport?.succeeded == 1 && addReport?.failures.count == 1, "mixed tag write reports one success and one real permission failure")
        verify(try tags(good).contains("红色") && !tags(locked).contains("红色") && tags(locked).contains("保留"), "partial tag addition keeps successful metadata and locked source")
        verify(controller.footer.stringValue.contains("1/2") && controller.footer.stringValue.contains("1 项失败"), "tag failure feedback is not replaced by a success claim")
        _ = await waitUntil { pane.diagnosticEntryCount == 2 }; pane.diagnosticSelect([good, locked])
        verify(clickTagButton(pane, tooltip: "清除所有标签"), "clear-tags button exists")
        verify(pane.lastTagMutationReport?.succeeded == 1 && pane.lastTagMutationReport?.failures.count == 1, "clear tags also reports partial failure")
        verify(try tags(good).isEmpty && tags(locked).contains("保留"), "failed clear preserves the locked file tags")
        _ = await waitUntil { pane.diagnosticEntryCount == 2 }; pane.diagnosticSelect([locked])
        verify(clickTagButton(pane, tooltip: "添加「红色」标签"), "locked-only tag button exists")
        verify(pane.lastTagMutationReport?.succeeded == 0 && pane.lastTagMutationReport?.failures.count == 1 && !controller.footer.stringValue.hasPrefix("✓"), "all-failed tag operation never claims success")
        try fm.setAttributes([.immutable: false], ofItemAtPath: locked.path)
        _ = await waitUntil { pane.diagnosticEntryCount == 2 }; pane.diagnosticSelect([good, locked])
        verify(clickTagButton(pane, tooltip: "添加「红色」标签"), "retry tag button exists")
        verify(pane.lastTagMutationReport?.succeeded == 2 && pane.lastTagMutationReport?.failures.isEmpty == true, "unlocked tag retry reports complete success")
        verify(try tags(good).contains("红色") && tags(locked).contains("红色"), "successful tag retry updates both files")
        try TagColorHelper.applyTagsWithFinderColors(["红色"], to: good)
        try TagColorHelper.applyTagsWithFinderColors(["蓝色"], to: locked)
        pane.refresh(); _ = await waitUntil { pane.diagnosticEntryCount == 2 }; pane.diagnosticSelect([good, locked])
        verify(clickTagButton(pane, tooltip: "清除所有标签"), "clear-tags remains available for mixed files with no common tag")
        verify(try tags(good).isEmpty && tags(locked).isEmpty, "mixed disjoint tags can both be cleared")
        verify(taskErrors.isEmpty, "context creation tasks completed without hidden errors")

        var preferences = [Bool]()
        pane.defaultFolderAppSetter = { prefer, completion in preferences.append(prefer); completion(false) }
        _ = pane.perform(NSSelectorFromString("setPaneFlowAsDefaultOpener:"), with: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        verify(preferences == [true] && controller.footer.stringValue.contains("未能更改") && !controller.footer.stringValue.hasPrefix("✓"), "denied PaneFlow-default callback shows failure")
        _ = pane.perform(NSSelectorFromString("setFinderAsDefaultOpener:"), with: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        verify(preferences == [true, false] && controller.footer.stringValue.contains("未能更改"), "denied system-default callback shows failure")
        pane.defaultFolderAppSetter = { prefer, completion in preferences.append(prefer); completion(true) }
        _ = pane.perform(NSSelectorFromString("setPaneFlowAsDefaultOpener:"), with: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        verify(controller.footer.stringValue.contains("✓ 已将 PaneFlow"), "successful default callback reports success")
        _ = pane.perform(NSSelectorFromString("setFinderAsDefaultOpener:"), with: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        verify(controller.footer.stringValue.contains("✓ 已恢复使用"), "successful system-default callback reports success")
        pane.defaultFolderAppSetter = nil
    }

    private static func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<160 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }
    private static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private static func clickTagButton(_ pane: BrowserPane, tooltip: String) -> Bool {
        let menu = NSMenu(); pane.menuWillOpen(menu)
        guard let bar = menu.items.compactMap(\.view).first(where: { $0 is TagDotBarView }),
              let button = descendants(bar).compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == tooltip }) else { return false }
        button.performClick(nil)
        return true
    }
}

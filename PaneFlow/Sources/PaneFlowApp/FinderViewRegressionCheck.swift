import AppKit
import PaneFlowCore

/// Reproduces the Finder comparison cases using native selection delegates and real file watchers.
@MainActor enum FinderViewRegressionCheck {
    static func run(_ originalController: FileWindow, fixture: URL, check: (Bool, String) -> Void) async throws {
        guard SmokeCheck.output != nil else { return }
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("访达视图回归", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        func directory(_ name: String) throws -> URL {
            let u = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: u, withIntermediateDirectories: true)
            return u
        }
        func file(_ directory: URL, _ name: String, _ content: String = "fixture") throws -> URL {
            let u = directory.appendingPathComponent(name)
            try Data(content.utf8).write(to: u)
            return u
        }
        func same(_ a: URL?, _ b: URL) -> Bool { a.map(FileSelection.key) == FileSelection.key(b) }
        func selected(_ pane: BrowserPane, _ urls: [URL]) -> Bool {
            Set(pane.selectedURLs.map(FileSelection.key)) == Set(urls.map(FileSelection.key))
        }
        func checkView(_ condition: Bool, _ label: String) { check(condition, "Finder view regression: " + label) }
        let keyOpen = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: "o", charactersIgnoringModifiers: "o", isARepeat: false, keyCode: 31)
        let keyDown = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125)
        let doubleClick = NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 2, pressure: 0)
        let plainDoubleClick = NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 2, pressure: 0)
        let singleClick = NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)
        guard keyOpen != nil, keyDown != nil, doubleClick != nil, plainDoubleClick != nil, singleClick != nil else {
            throw NSError(domain: "PaneFlow.Regression", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to create native open gesture fixtures"])
        }
        checkView(!FileOpenGesture.requestsNewTab(keyOpen), "Command-O enters the selected folder without requesting a new tab")
        checkView(!FileOpenGesture.requestsNewTab(keyDown), "Command-Down enters the selected folder without requesting a new tab")
        checkView(FileOpenGesture.requestsNewTab(doubleClick), "Command-double-click requests a new folder tab")
        checkView(!FileOpenGesture.requestsNewTab(plainDoubleClick) && !FileOpenGesture.requestsNewTab(singleClick), "ordinary double-click and Command-single-click do not request a new tab")
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let priorSession = SmokeCheck.preferences.object(forKey: "session.v1")
        let controller = FileWindow(clipboard: FileClipboard(pasteboard: pb))
        var extraPanes = [BrowserPane]()
        defer {
            controller.panes.forEach { $0.stopTagSearch() }
            extraPanes.forEach { $0.stopTagSearch() }
            controller.window?.close()
            if let priorSession { SmokeCheck.preferences.set(priorSession, forKey: "session.v1") }
            else { SmokeCheck.preferences.removeObject(forKey: "session.v1") }
            originalController.window?.makeKeyAndOrderFront(nil)
        }
        let files = try directory("files")
        let a = try file(files, "a.txt"), b = try file(files, "b.txt")
        controller.state = SessionState(workspaces: [WorkspaceState(name: "视图回归", layout: 0, paths: [files.path])], selected: 0, favorites: [], stash: [])
        controller.buildWorkspace(); controller.showWindow(nil)
        let pane = controller.active!
        checkView(await wait { pane.diagnosticEntryCount == 2 }, "list fixture loads")
        guard let aRow = pane.diagnosticRow(of: a), let bRow = pane.diagnosticRow(of: b) else { return }
        // Do not use diagnosticSelect: it writes both views and hid the original defect.
        pane.diagnosticTable.selectRowIndexes(IndexSet(integer: aRow), byExtendingSelection: false)
        pane.setDiagnosticView(1)
        checkView(selected(pane, [a]), "list selection survives a switch to icons")
        pane.diagnosticIcons.selectionIndexPaths = [IndexPath(item: bRow, section: 0)]
        pane.setDiagnosticView(0)
        checkView(selected(pane, [b]), "icon selection survives a switch to list")
        pane.setDiagnosticView(3)
        checkView(selected(pane, [b]), "gallery retains the list selection")
        pane.setDiagnosticView(0)

        pane.setFilter("txt")
        _ = await wait { pane.diagnosticEntryCount == 2 }
        pane.diagnosticTable.selectRowIndexes(IndexSet(integer: pane.diagnosticRow(of: a)!), byExtendingSelection: false)
        pane.refresh()
        checkView(await wait { pane.diagnosticEntryCount == 2 && selected(pane, [a]) }, "filtered refresh restores selection after async filtering")
        pane.setFilter("b.txt")
        checkView(await wait { pane.diagnosticEntryCount == 1 && pane.selectedURLs.isEmpty }, "filtering out a selected item does not select another file")
        pane.setFilter("")
        _ = await wait { pane.diagnosticEntryCount == 2 }
        pane.diagnosticTable.selectRowIndexes(IndexSet(integer: pane.diagnosticRow(of: b)!), byExtendingSelection: false)
        pane.setDiagnosticView(2)
        checkView(await wait { selected(pane, [b]) }, "list-to-columns retains a visible selected file")
        pane.setDiagnosticView(0)
        checkView(await wait { pane.diagnosticEntryCount == 2 && selected(pane, [b]) }, "columns-to-list retains the selected file")

        let base = try directory("navigation")
        let child = try directory("navigation/child"), sibling = try directory("navigation/sibling")
        let nested = try directory("navigation/child/nested")
        _ = try file(child, "note.txt")
        pane.navigate(base); pane.setDiagnosticView(2)
        checkView(await wait { pane.diagnosticURLs.contains(where: { same($0, child) }) }, "column root loads")
        let initialHistory = pane.history.count
        guard let parentTable = pane.diagnosticColumnTable,
              let childRow = pane.diagnosticURLs.firstIndex(where: { same($0, child) }),
              let siblingRow = pane.diagnosticURLs.firstIndex(where: { same($0, sibling) }) else { return }
        parentTable.selectRowIndexes(IndexSet(integer: childRow), byExtendingSelection: false)
        checkView(await wait { same(pane.currentURL, child) && selected(pane, [child]) }, "expanding a folder keeps it selected for file operations")
        checkView(parentTable.selectedRow == childRow, "expanded folder remains visibly selected")
        checkView(pane.history.count == initialHistory + 1, "one column navigation creates one history entry")
        let historyAfterChild = pane.history.count
        parentTable.selectRowIndexes(IndexSet(integer: siblingRow), byExtendingSelection: false)
        checkView(await wait { same(pane.currentURL, sibling) && selected(pane, [sibling]) }, "choosing a sibling switches the operation target")
        checkView(pane.history.count == historyAfterChild + 1, "sibling navigation does not insert an intermediate parent history entry")
        pane.goBack()
        checkView(await wait { same(pane.currentURL, child) && pane.diagnosticURLs.contains(where: { same($0, nested) }) }, "back returns to the previous column directory")
        checkView(pane.forward.last.map { same($0, sibling) } == true, "back preserves the forward target")
        guard let childTable = pane.diagnosticColumnTable,
              let nestedRow = pane.diagnosticURLs.firstIndex(where: { same($0, nested) }) else { return }
        childTable.selectRowIndexes(IndexSet(integer: nestedRow), byExtendingSelection: false)
        checkView(await wait { same(pane.currentURL, nested) }, "new branch opens from a restored column directory")
        checkView(pane.forward.isEmpty, "new column navigation clears the obsolete forward branch")

        let refreshed = try directory("column-refresh")
        _ = try file(refreshed, "a.txt")
        let rb = try file(refreshed, "b.txt")
        pane.navigate(refreshed)
        checkView(await wait { pane.diagnosticEntryCount == 2 }, "column refresh fixture loads")
        guard let columnTable = pane.diagnosticColumnTable,
              let rbRow = pane.diagnosticURLs.firstIndex(where: { same($0, rb) }) else { return }
        columnTable.selectRowIndexes(IndexSet(integer: rbRow), byExtendingSelection: false)
        let zero = try file(refreshed, "0.txt")
        checkView(await wait { pane.diagnosticURLs.contains(where: { same($0, zero) }) && selected(pane, [rb]) }, "directory watcher inserts an earlier item without changing the selected URL")
        try fm.removeItem(at: rb)
        checkView(await wait { !pane.diagnosticURLs.contains(where: { same($0, rb) }) && pane.selectedURLs.isEmpty }, "deleting the selected column item clears selection rather than selecting its neighbour")
        let result = try file(refreshed, "search-result.txt")
        pane.pendingSelectURL = result
        pane.navigate(refreshed)
        checkView(await wait { selected(pane, [result]) }, "pending file selection is restored after a column directory scan")

        let settings = try directory("settings")
        _ = try file(settings, "a-small.txt", "s")
        _ = try file(settings, "z-large.txt", "larger file")
        _ = try file(settings, ".hidden.txt", "hh")
        pane.navigate(settings); pane.setDiagnosticView(0)
        _ = await wait { pane.diagnosticEntryCount == 2 }
        pane.diagnosticTable.sortDescriptors = [NSSortDescriptor(key: "size", ascending: false)]
        pane.tableView(pane.diagnosticTable, sortDescriptorsDidChange: [])
        pane.toggleHidden()
        checkView(await wait { pane.diagnosticEntryCount == 3 && pane.diagnosticURLs.first?.lastPathComponent == "z-large.txt" }, "sort and hidden settings apply before session capture")
        let expected = pane.diagnosticURLs.map(\.lastPathComponent)
        let encoded = try JSONEncoder().encode(pane.tabSnapshot())
        let decoded = try JSONDecoder().decode([PaneTabState].self, from: encoded)
        let restored = BrowserPane(url: settings, tabs: decoded)
        _ = restored.view; extraPanes.append(restored)
        checkView(await wait { restored.hidden && restored.diagnosticURLs.map(\.lastPathComponent) == expected }, "sort order and hidden setting survive session encode and restore")
        checkView(restored.diagnosticTable.sortDescriptors.first?.key == "size" && restored.diagnosticTable.sortDescriptors.first?.ascending == false, "restored sort header agrees with the actual order")
        pane.newTab(files); _ = await wait { pane.diagnosticEntryCount == 2 }
        checkView(!pane.hidden, "new tab keeps its own default hidden setting")
        pane.selectTab(0)
        checkView(await wait { pane.hidden && pane.diagnosticURLs.map(\.lastPathComponent) == expected }, "switching back restores the tab's sort and hidden preferences")
        let legacy = Data("{\"path\":\"/tmp\",\"history\":[],\"forward\":[],\"mode\":0}".utf8)
        checkView((try? JSONDecoder().decode(PaneTabState.self, from: legacy)) != nil, "old sessions without sort and hidden fields still decode")

        let target = try directory("link-target")
        let link = root.appendingPathComponent("shortcut")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        checkView(DropPolicy.operation(urls: [link], destination: target, allowed: .copy, flags: []) == .copy, "a symbolic link can be copied into its target directory")
        let copied = try FileOperations.copy(link, to: target)
        checkView((try copied.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == true, "allowed symbolic-link copy preserves the link itself")
        let inside = try directory("link-target/inside")
        checkView(DropPolicy.operation(urls: [target], destination: inside, allowed: .copy, flags: []).isEmpty, "real folder descendant protection still rejects recursive copies")
        let aliasDestination = root.appendingPathComponent("inside-link")
        try fm.createSymbolicLink(at: aliasDestination, withDestinationURL: inside)
        checkView(DropPolicy.operation(urls: [target], destination: aliasDestination, allowed: .copy, flags: []).isEmpty, "a destination alias into a real folder's descendant remains protected")
    }

    private static func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<160 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }
}

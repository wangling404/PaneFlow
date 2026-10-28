import AppKit
import PaneFlowCore

/// Exercises real selection and result actions with generated files and a captured open boundary.
@MainActor enum FinderOpenSearchRegressionCheck {
    static func run(_ original: FileWindow, fixture: URL, check: (Bool, String) -> Void) async throws {
        guard SmokeCheck.output != nil else { return }
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("访达打开与搜索回归", isDirectory: true)
        let origin = root.appendingPathComponent("origin", isDirectory: true)
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        let firstFolder = documents.appendingPathComponent("first", isDirectory: true)
        let secondFolder = documents.appendingPathComponent("second", isDirectory: true)
        for url in [origin, firstFolder, secondFolder] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        let first = documents.appendingPathComponent("a.txt"), second = documents.appendingPathComponent("b.txt")
        try Data("first".utf8).write(to: first); try Data("second".utf8).write(to: second)
        func locations(_ urls: [URL]) -> Set<URL> { Set(urls.map(DropPolicy.canonical)) }
        func checkAction(_ result: Bool, _ name: String) { check(result, "finder open/search: " + name) }
        func wait(_ predicate: () -> Bool) async -> Bool {
            for _ in 0..<140 {
                if predicate() { return true }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return predicate()
        }
        let priorSession = SmokeCheck.preferences.object(forKey: "session.v1")
        let board = NSPasteboard.withUniqueName()
        let controller = FileWindow(clipboard: FileClipboard(pasteboard: board))
        defer {
            controller.searchPanel?.close(); controller.stopSearch()
            controller.panes.forEach { $0.stopTagSearch() }; controller.window?.close()
            board.releaseGlobally()
            if let priorSession { SmokeCheck.preferences.set(priorSession, forKey: "session.v1") }
            else { SmokeCheck.preferences.removeObject(forKey: "session.v1") }
            original.window?.makeKeyAndOrderFront(nil)
        }
        controller.state = SessionState(workspaces: [WorkspaceState(name: "打开与搜索", layout: 0, paths: [documents.path])], selected: 0, favorites: [], stash: [])
        controller.buildWorkspace(); controller.showWindow(nil)
        let pane = controller.active!
        var opened: [URL] = []
        pane.onOpenFiles = { opened.append(contentsOf: $0) }
        for mode in [0, 1, 2, 3] {
            pane.setDiagnosticView(mode); pane.navigate(documents)
            checkAction(await wait { pane.diagnosticEntryCount == 4 }, "mode \(mode) fixtures load")
            let rows = IndexSet(pane.diagnosticURLs.indices.filter { locations([first, second]).contains(DropPolicy.canonical(pane.diagnosticURLs[$0])) })
            if mode == 1 { pane.diagnosticIcons.selectionIndexPaths = Set(rows.map { IndexPath(item: $0, section: 0) }) }
            else if mode == 2 { pane.diagnosticColumnTable?.selectRowIndexes(rows, byExtendingSelection: false) }
            else { pane.diagnosticTable.selectRowIndexes(rows, byExtendingSelection: false) }
            opened = []; pane.openSelected()
            checkAction(locations(opened) == locations([first, second]), "mode \(mode) opens every selected document")
        }
        pane.setDiagnosticView(0); pane.navigate(documents)
        _ = await wait { pane.diagnosticEntryCount == 4 }
        let count = pane.tabs.count
        opened = []; pane.openItems([firstFolder, first, secondFolder, second])
        let newPaths = pane.tabSnapshot().suffix(2).map { URL(fileURLWithPath: $0.path) }
        checkAction(pane.tabs.count == count + 2 && locations(newPaths) == locations([firstFolder, secondFolder]), "mixed multi-open creates a tab for each selected folder")
        checkAction(locations(opened) == locations([first, second]), "mixed multi-open still opens every document")
        pane.closeOtherTabs(keeping: 0)

        for mode in [0, 1, 2, 3] {
            pane.setDiagnosticView(mode); pane.navigate(origin)
            _ = await wait { pane.diagnosticEntryCount == 0 }
            pane.setFilter("will-not-match")
            controller.presentSearch([second], term: "b")
            let button = NSButton(); button.tag = 0
            controller.openSearchResult(button)
            checkAction(await wait { locations(pane.selectedURLs) == locations([second]) }, "mode \(mode) result action reveals and selects the exact file")
            checkAction(DropPolicy.canonical(pane.currentURL) == DropPolicy.canonical(documents) && pane.filterText.isEmpty, "mode \(mode) search clears stale filters and uses the result directory")
        }
        pane.setDiagnosticView(0); pane.navigate(origin)
        controller.presentSearch([firstFolder], term: "first")
        let folderButton = NSButton(); folderButton.tag = 0; controller.openSearchResult(folderButton)
        checkAction(await wait { locations(pane.selectedURLs) == locations([firstFolder]) }, "folder search result is selected in its containing directory")
        let missing = documents.appendingPathComponent("removed-result.txt")
        controller.presentSearch([missing], term: "removed")
        let before = pane.currentURL
        let missingButton = NSButton(); missingButton.tag = 0; controller.openSearchResult(missingButton)
        checkAction(pane.currentURL == before && controller.footer.stringValue.contains("已不存在"), "missing result reports the error without changing directory")
        controller.searchResults = []
        controller.openSearchResult(missingButton)
        checkAction(pane.currentURL == before, "out-of-date result index is ignored safely")
    }
}

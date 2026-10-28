import AppKit
import PaneFlowCore

/// Explicit smoke-test scenarios for address editing and tag-view action targets.
/// Uses an independent window, generated files, and a private pasteboard.
@MainActor enum PathRegressionCheck {
    static func run(_ originalController: FileWindow, fixture: URL, check: (Bool, String) -> Void) async throws {
        guard SmokeCheck.output != nil else { return }
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("路径标签回归", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        func directory(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func same(_ actual: URL?, _ expected: URL) -> Bool {
            actual.map(DropPolicy.canonical) == DropPolicy.canonical(expected)
        }
        func locations(_ urls: [URL]) -> Set<URL> { Set(urls.map(DropPolicy.canonical)) }
        func checkPath(_ condition: Bool, _ label: String) { check(condition, "path regression: " + label) }

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let priorSession = SmokeCheck.preferences.object(forKey: "session.v1")
        let controller = FileWindow(clipboard: FileClipboard(pasteboard: pasteboard))
        defer {
            controller.panes.forEach { $0.stopTagSearch() }
            controller.window?.close()
            if let priorSession { SmokeCheck.preferences.set(priorSession, forKey: "session.v1") }
            else { SmokeCheck.preferences.removeObject(forKey: "session.v1") }
            originalController.window?.makeKeyAndOrderFront(nil)
        }
        let origin = try directory("origin"), destination = try directory("目标 folder")
        controller.state = SessionState(workspaces: [WorkspaceState(name: "路径标签回归", layout: 1, paths: [origin.path, destination.path])], selected: 0, favorites: [], stash: [])
        controller.buildWorkspace(); controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
        let pane = controller.panes[0]
        controller.activate(pane)
        guard let field = descendants(pane.view).first(where: { $0 is AddressTextField }) as? AddressTextField else {
            checkPath(false, "address text field is attached")
            return
        }

        let dollar = try directory("money$dollar"), brackets = try directory("square[1]")
        let apostrophe = try directory("O'Brien"), literalBackslash = try directory("literal\\name")
        let literalPercent = try directory("percent%20name"), separator = try directory("a · /tmp")
        _ = try directory("tail-space")
        let trailingSpace = try directory("tail-space ")
        let inputs: [(String, String, URL)] = [
            ("plain absolute path", destination.path, destination),
            ("legacy tag-prefixed path", "标签：笔记 · " + destination.path, destination),
            ("quoted path and trailing newline", "\"" + destination.path + "\"\n", destination),
            ("tag prefix followed by quoted path", "标签：笔记 · \"" + destination.path + "\"", destination),
            ("file URL with Chinese and spaces", destination.absoluteString, destination),
            ("shell escaped spaces", destination.path.replacingOccurrences(of: " ", with: "\\ "), destination),
            ("shell escaped dollar", dollar.path.replacingOccurrences(of: "$", with: "\\$"), dollar),
            ("shell escaped brackets", brackets.path.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]"), brackets),
            ("own shell-escaped apostrophe round trip", BrowserPane.shellEscaped(apostrophe.path), apostrophe),
            ("literal backslash name", literalBackslash.path, literalBackslash),
            ("literal percent name", literalPercent.path, literalPercent),
            ("literal middle-dot directory is not a tag prefix", separator.path, separator),
            ("literal trailing space wins over its existing trimmed sibling", trailingSpace.path, trailingSpace)
        ]
        for (label, input, expected) in inputs {
            pane.navigate(origin)
            checkPath(pane.enterDirectoryPath(input) && same(pane.currentURL, expected), label)
        }
        pane.navigate(origin)
        let invalid = root.appendingPathComponent("missing").path + "/tmp"
        checkPath(!pane.enterDirectoryPath(invalid) && same(pane.currentURL, origin), "missing path cannot recover an unrelated existing suffix")

        let pastedInputs: [(String, String, URL)] = [
            ("plain", destination.path, destination),
            ("quoted", "\"" + destination.path + "\"", destination),
            ("single quoted", "'" + destination.path + "'", destination),
            ("legacy prefix and quotes", "标签：笔记 · \"" + destination.path + "\"", destination),
            ("file URL", destination.absoluteString, destination),
            ("literal trailing space with existing trimmed sibling", trailingSpace.path, trailingSpace)
        ]
        for (label, input, expected) in pastedInputs {
            pane.navigate(origin); pane.focusPath()
            guard let editor = field.currentEditor() as? AddressFieldEditor else {
                checkPath(false, "custom field editor attached for \(label) paste")
                continue
            }
            checkPath(editor.selectedRange().length == (editor.string as NSString).length, "focus selects the complete address before \(label) paste")
            // Reproduce the original bug: paste at an insertion point, with nothing selected.
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
            pasteboard.clearContents(); pasteboard.setString(input, forType: .string)
            editor.paste(from: pasteboard)
            checkPath(await waitUntil { same(pane.currentURL, expected) }, "\(label) paste replaces the old address and opens its destination")
            pane.cancelPathEditing(); pane.focusFiles()
        }
        pane.navigate(origin); pane.focusPath()
        if let editor = field.currentEditor() as? AddressFieldEditor {
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
            pasteboard.clearContents(); pasteboard.writeObjects([destination as NSURL])
            editor.paste(from: pasteboard)
            checkPath(await waitUntil { same(pane.currentURL, destination) }, "file-URL pasteboard data replaces the old address")
            pane.cancelPathEditing(); pane.focusFiles()
        } else { checkPath(false, "custom field editor attached for file-URL data") }
        let partialEditor = AddressFieldEditor()
        partialEditor.string = "prefix-"
        partialEditor.setSelectedRange(NSRange(location: 7, length: 0))
        pasteboard.clearContents(); pasteboard.setString("suffix", forType: .string)
        partialEditor.paste(from: pasteboard)
        checkPath(partialEditor.string == "prefix-suffix", "partial-text insertion reads the supplied private pasteboard")

        let tagFolder = try directory("Documents/work")
        let tagParent = tagFolder.deletingLastPathComponent()
        let oneTag = "PaneFlow-smoke-path-one-" + UUID().uuidString
        try tag([tagFolder], name: oneTag)
        let oldSelection = origin.appendingPathComponent("old-selection.txt")
        try Data("previous directory selection".utf8).write(to: oldSelection)
        pane.navigate(origin)
        checkPath(await waitUntil { locations(pane.diagnosticURLs) == locations([oldSelection]) }, "original directory fixture loads before selecting the tag")
        pane.diagnosticSelect([oldSelection])
        checkPath(locations(pane.selectedURLs) == locations([oldSelection]), "ordinary item is selected before switching to the sidebar tag")
        controller.state.customTags = [oneTag]
        controller.rebuildSidebar()
        checkPath(!same(origin, tagParent), "tag result parent differs from the original directory")
        let sidebarTable = controller.sidebar.diagnosticTable
        let tagRow = (0..<sidebarTable.numberOfRows).first { row in
            (controller.sidebar.tableView(sidebarTable, viewFor: sidebarTable.tableColumns.first, row: row) as? NSTableCellView)?.textField?.stringValue == oneTag
        }
        checkPath(tagRow != nil, "sidebar contains the single-result tag row")
        if let tagRow { sidebarTable.selectRowIndexes(IndexSet(integer: tagRow), byExtendingSelection: false) }
        checkPath(await waitUntil { pane.selectedTag == oneTag && locations(pane.diagnosticURLs) == locations([tagFolder]) }, "selecting the actual sidebar tag row loads its result")
        checkPath(pane.selectedURLs.isEmpty, "switching to a sidebar tag clears the previous directory selection")
        checkPath(same(pane.displayedAddressURL, tagParent), "unselected work tag result displays its Documents parent")
        checkPath(same(URL(fileURLWithPath: field.stringValue), tagParent) && !field.stringValue.hasPrefix("标签"), "address control displays the containing directory rather than work itself")
        pane.copyCurrentPath(to: pasteboard)
        checkPath(pasteboard.string(forType: .string) == pane.displayedAddressURL.path, "address-copy button copies the displayed parent directory")
        controller.copyCurrentPath(to: pasteboard)
        checkPath(pasteboard.string(forType: .string) == pane.displayedAddressURL.path, "menu/keyboard copy uses the displayed parent without selection")
        checkPath(controller.activePaneIndicatorLabel.stringValue.contains("（Documents）"), "active-pane summary follows the tag result parent")
        checkTargets(controller, pane: pane, terminal: tagParent, editors: [tagParent], label: "unselected single folder", check: checkPath)
        if let output = SmokeCheck.output {
            let evidence: [String: Any] = [
                "trigger": "SourceSidebar table row selection",
                "tag": oneTag,
                "result": tagFolder.path,
                "origin": origin.path,
                "expected_address": tagParent.path,
                "actual_address": field.stringValue,
                "matches_parent": same(URL(fileURLWithPath: field.stringValue), tagParent)
            ]
            try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("tag-parent-address.json"))
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            if let view = controller.window?.contentView?.superview, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try png.write(to: output.appendingPathComponent("tag-parent-address.png"))
                }
            }
        }

        pane.diagnosticSelect([tagFolder])
        checkPath(same(pane.displayedAddressURL, tagParent), "selecting work keeps its containing directory in the address")
        checkPath(same(URL(fileURLWithPath: field.stringValue), tagParent), "address control remains the parent after selecting work")
        checkTargets(controller, pane: pane, terminal: tagFolder, editors: [tagFolder], label: "selected folder", check: checkPath)
        pane.diagnosticSelect([])
        checkPath(same(pane.displayedAddressURL, tagParent), "clearing work selection keeps its containing directory in the address")
        pane.diagnosticSelect([tagFolder])
        pane.openSelected()
        checkPath(await waitUntil { pane.selectedTag == nil && same(pane.currentURL, tagFolder) }, "opening the tagged folder enters work through the normal open-selection action")
        checkPath(same(pane.displayedAddressURL, tagFolder) && same(URL(fileURLWithPath: field.stringValue), tagFolder), "after entering work its normal directory address is work itself")

        let fileParent = try directory("files"), file = fileParent.appendingPathComponent("note.txt")
        try Data("path regression fixture".utf8).write(to: file)
        let fileTag = "PaneFlow-smoke-path-file-" + UUID().uuidString
        try tag([file], name: fileTag)
        pane.navigate(origin); pane.showTag(fileTag)
        checkPath(await waitUntil { locations(pane.diagnosticURLs) == locations([file]) }, "single tagged-file fixture loads")
        pane.diagnosticSelect([])
        checkPath(same(pane.displayedAddressURL, fileParent), "unselected single file supplies its containing directory")
        checkTargets(controller, pane: pane, terminal: fileParent, editors: [fileParent], label: "unselected single file", check: checkPath)
        pane.diagnosticSelect([file])
        checkPath(same(pane.displayedAddressURL, fileParent), "selected file keeps its containing directory in the address")
        checkTargets(controller, pane: pane, terminal: fileParent, editors: [file], label: "selected file", check: checkPath)

        let a = try directory("common/a"), b = try directory("common/b"), common = a.deletingLastPathComponent()
        let manyTag = "PaneFlow-smoke-path-many-" + UUID().uuidString
        try tag([a, b], name: manyTag)
        pane.navigate(origin); pane.showTag(manyTag)
        checkPath(await waitUntil { locations(pane.diagnosticURLs) == locations([a, b]) }, "sibling tagged-folder fixtures load")
        pane.diagnosticSelect([])
        checkPath(same(pane.displayedAddressURL, common), "unselected multiple results supply their common directory")
        checkTargets(controller, pane: pane, terminal: common, editors: [common], label: "unselected multiple results", check: checkPath)
        pane.diagnosticSelect([a, b])
        checkPath(same(pane.displayedAddressURL, common), "multiple selection supplies its common directory")
        checkTargets(controller, pane: pane, terminal: common, editors: [a, b], label: "multiple selection", check: checkPath)
        controller.copyCurrentPath(to: pasteboard)
        let copied = pasteboard.string(forType: .string)?.components(separatedBy: .newlines) ?? []
        checkPath(locations(copied.map { URL(fileURLWithPath: $0) }) == locations([a, b]), "copy still includes every selected path")

        let nested = try directory("common/a/child")
        let nestedTag = "PaneFlow-smoke-path-ancestor-" + UUID().uuidString
        try tag([a, nested], name: nestedTag)
        pane.navigate(origin); pane.showTag(nestedTag)
        checkPath(await waitUntil { locations(pane.diagnosticURLs) == locations([a, nested]) }, "ancestor and child tag fixtures load")
        pane.diagnosticSelect([a, nested])
        checkPath(same(pane.displayedAddressURL, common), "ancestor-and-child selection uses the common directory of their parents")

        // Keep one fixture under the source workspace (/Users) and one under the system
        // temporary directory (/private) to exercise a real common ancestor of '/'.
        let sourceWorkspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let crossRoot = sourceWorkspace.appendingPathComponent("research/evidence/path-regression-" + UUID().uuidString, isDirectory: true)
        let temporaryRoot = fm.temporaryDirectory.appendingPathComponent("PaneFlow-path-root-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: crossRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: crossRoot); TagColorHelper.recordTaggedURL(crossRoot, tags: []) }
        try fm.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temporaryRoot); TagColorHelper.recordTaggedURL(temporaryRoot, tags: []) }
        checkPath(BrowserPane.commonDirectory(for: [crossRoot, temporaryRoot])?.path == "/", "cross-root fixture has '/' as its common ancestor")
        let rootTag = "PaneFlow-smoke-path-root-" + UUID().uuidString
        try tag([crossRoot, temporaryRoot], name: rootTag)
        // /private is hidden on macOS. This case tests a common '/' parent, independently
        // of the hidden-ancestor policy exercised by the integration regression suite.
        let previousHidden = pane.hidden
        if !pane.hidden { pane.toggleHidden() }
        pane.navigate(origin); pane.showTag(rootTag)
        checkPath(await waitUntil { locations(pane.diagnosticURLs) == locations([crossRoot, temporaryRoot]) }, "cross-root tag fixtures load")
        let filesystemRoot = URL(fileURLWithPath: "/", isDirectory: true)
        pane.diagnosticSelect([])
        checkPath(same(pane.displayedAddressURL, filesystemRoot), "unselected cross-root results preserve '/' as the displayed directory")
        checkTargets(controller, pane: pane, terminal: filesystemRoot, editors: [filesystemRoot], label: "unselected cross-root results", check: checkPath)
        pane.diagnosticSelect([crossRoot, temporaryRoot])
        checkPath(same(pane.displayedAddressURL, filesystemRoot), "selected cross-root results preserve '/' as the displayed directory")
        if pane.hidden != previousHidden { pane.toggleHidden() }

        // Ordinary directory behavior should remain unchanged by tag-specific fixes.
        pane.navigate(fileParent)
        checkPath(await waitUntil { locations(pane.diagnosticURLs) == locations([file]) }, "ordinary directory fixture loads")
        pane.diagnosticSelect([file])
        checkTargets(controller, pane: pane, terminal: fileParent, editors: [file], label: "ordinary selected file", check: checkPath)
        pane.navigate(common)
        checkPath(await waitUntil { locations(pane.diagnosticURLs) == locations([a, b]) }, "ordinary sibling folders load")
        pane.diagnosticSelect([a])
        checkTargets(controller, pane: pane, terminal: a, editors: [a], label: "ordinary selected folder", check: checkPath)
    }

    private static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private static func waitUntil(_ predicate: () -> Bool) async -> Bool {
        for _ in 0..<80 {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return predicate()
    }
    private static func tag(_ urls: [URL], name: String) throws {
        for url in urls {
            try FileOperations.setTags([name], for: url)
            // This suite verifies address semantics independently of Spotlight latency.
            TagColorHelper.recordTaggedURL(url, tags: [name])
        }
    }
    private static func checkTargets(_ controller: FileWindow, pane: BrowserPane, terminal: URL, editors: [URL], label: String, check: (Bool, String) -> Void) {
        check(controller.currentTargetDirectoryForTerminal().map(DropPolicy.canonical) == DropPolicy.canonical(terminal), "\(label): pane terminal target")
        check(Set(controller.currentTargetURLsForEditor().map(DropPolicy.canonical)) == Set(editors.map(DropPolicy.canonical)), "\(label): pane editor targets")
        let menu = NSMenu(); pane.menuWillOpen(menu)
        let terminalItem = menu.items.first { $0.representedObject as? String == "terminal" }
        let terminalTarget = (terminalItem?.submenu?.items.first?.representedObject as? (ExternalAppInfo, URL))?.1
        check(terminalTarget.map(DropPolicy.canonical) == DropPolicy.canonical(terminal), "\(label): terminal submenu target")
        let editorItem = menu.items.first { $0.representedObject as? String == "editor" }
        let editorTargets = (editorItem?.submenu?.items.first?.representedObject as? (ExternalAppInfo, [URL]))?.1
        check(editorTargets.map { Set($0.map(DropPolicy.canonical)) } == Set(editors.map(DropPolicy.canonical)), "\(label): editor submenu targets")
    }
}

import AppKit
import PaneFlowCore

/// Development-only checks, explicitly selected with --smoke-test <output-directory>.
/// Uses an isolated UserDefaults suite and generated fixtures; never mutates user's files.
enum SmokeCheck {
    static var output: URL? {
        guard let i = CommandLine.arguments.firstIndex(of: "--smoke-test"), CommandLine.arguments.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true).standardizedFileURL
    }
    static let preferences: UserDefaults = output == nil ? .standard : UserDefaults(suiteName: "local.paneflow.smoke.\(ProcessInfo.processInfo.processIdentifier)")!
    @MainActor static func run(_ controller: FileWindow) async {
        guard let output = output else { return }
        var records: [String] = []; var failure = false
        func check(_ condition: Bool, _ label: String) {
            records.append((condition ? "PASS " : "FAIL ") + label)
            if !condition { failure = true }
            try? records.joined(separator: "\n").write(to: output.appendingPathComponent("ui-smoke.txt"), atomically: true, encoding: .utf8)
        }
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let fixture = output.appendingPathComponent("fixture", isDirectory: true)
            try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
            for directory in ["文稿", "图片", "归档"] { try FileManager.default.createDirectory(at: fixture.appendingPathComponent(directory), withIntermediateDirectories: true) }
            for name in ["欢迎.txt", "report-2026.csv", "project.json"] { try Data("PaneFlow smoke fixture\n".utf8).write(to: fixture.appendingPathComponent(name)) }
            let appFixture = fixture.appendingPathComponent("示例应用.app")
            if !FileManager.default.fileExists(atPath: appFixture.path) { try FileManager.default.copyItem(at: Bundle.main.bundleURL, to: appFixture) }
            let legacy = "{\"workspaces\":[{\"name\":\"旧工作区\",\"layout\":0,\"paths\":[\"/tmp\"]}],\"selected\":0,\"favorites\":[],\"stash\":[]}"
            check((try? JSONDecoder().decode(SessionState.self, from: Data(legacy.utf8))) != nil, "old session format remains readable")
            controller.state.workspaces = [WorkspaceState(name: "验收工作区", layout: 1, paths: [fixture.path, fixture.appendingPathComponent("文稿").path])]; controller.state.selected = 0
            for layout in FileWindow.layouts.indices {
                controller.state.workspaces[0].layout = layout; controller.buildWorkspace()
                controller.window?.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 100_000_000)
                check((controller.window?.frame.width ?? 0) <= (NSScreen.main?.visibleFrame.width ?? 1440), "layout \(layout + 1) fits screen width")
                check(controller.panes.count == FileWindow.layouts[layout].reduce(0, +), "layout \(layout + 1) pane count")
                check(controller.panes.allSatisfy { $0.view.frame.width > 80 && $0.view.frame.height > 70 }, "layout \(layout + 1) visible frames")
                check(controller.body.frame.height > (controller.window?.contentView?.frame.height ?? 0) - 120, "layout \(layout + 1) fills window")
            }
            controller.state.workspaces[0].layout = 1; controller.buildWorkspace(); try await Task.sleep(nanoseconds: 500_000_000)
            check(controller.activePaneIndicatorLabel.stringValue.contains("第 1/2 栏"), "active pane indicator shows current pane position")
            for mode in 0..<4 {
                controller.active?.setDiagnosticView(mode); try await Task.sleep(nanoseconds: 250_000_000)
                check(controller.active?.view.window != nil, "view \(mode) attached to window")
                controller.window?.contentView?.layoutSubtreeIfNeeded()
            }
            controller.active?.setDiagnosticView(0)
            if let pane = controller.active {
                pane.navigate(fixture); try await Task.sleep(nanoseconds: 300_000_000)
                pane.setFilter("report"); pane.newTab(fixture.appendingPathComponent("文稿"))
                try await Task.sleep(nanoseconds: 300_000_000)
                check(pane.tabs.count == 2 && pane.selectedTab == 1, "new tab within one pane")
                check(pane.currentURL.lastPathComponent == "文稿" && pane.diagnosticEntryCount == 0, "new tab displays its own directory")
                pane.duplicateTab(1); try await Task.sleep(nanoseconds: 150_000_000)
                check(pane.tabs.count == 3, "duplicate tab within one pane")
                pane.closeTab(2)
                pane.selectTab(0); try await Task.sleep(nanoseconds: 300_000_000)
                check(pane.currentURL.standardizedFileURL == fixture.standardizedFileURL && pane.filterText == "report", "switch tab restores path and filter")
                controller.snapshot()
                let encoded = try JSONEncoder().encode(controller.state)
                controller.state = try JSONDecoder().decode(SessionState.self, from: encoded)
                controller.buildWorkspace(); try await Task.sleep(nanoseconds: 300_000_000)
                let restored = controller.active!
                check(restored.tabs.count == 2 && restored.selectedTab == 0 && restored.filterText == "report", "tab session survives save and restore")
                restored.selectTab(1); try await Task.sleep(nanoseconds: 200_000_000)
                check(restored.currentURL.lastPathComponent == "文稿", "restored second tab path")
                restored.closeTab(1); check(restored.tabs.count == 1 && restored.currentURL.standardizedFileURL == fixture.standardizedFileURL, "close active tab selects remaining tab")
                check(restored.enterDirectoryPath(fixture.appendingPathComponent("文稿").absoluteString), "enter file URL directory")
                let beforeInvalid = restored.currentURL
                check(!restored.enterDirectoryPath(fixture.appendingPathComponent("不存在").path) && restored.currentURL == beforeInvalid, "invalid path leaves current directory unchanged")
                check(restored.enterDirectoryPath(fixture.appendingPathComponent("欢迎.txt").path) && restored.currentURL.standardizedFileURL == fixture.standardizedFileURL, "enter file path navigates to parent directory")
                restored.navigate(fixture); restored.setFilter(""); try await Task.sleep(nanoseconds: 400_000_000)
                var loadedIcon: NSImage?
                AppIconCache.shared.request(appFixture) { loadedIcon = $0 }
                for _ in 0..<50 where loadedIcon == nil { try await Task.sleep(nanoseconds: 100_000_000) }
                check(loadedIcon != nil, "application icon is fetched from macOS")
                let displayedIcon = restored.diagnosticImage(for: appFixture)
                check(displayedIcon?.tiffRepresentation != nil && displayedIcon?.tiffRepresentation == loadedIcon?.tiffRepresentation, "application row displays actual system app icon")
                check(TagColorHelper.dotImage(for: "红色").isValid, "color tag dot image renders")
                check(!ExternalAppDetector.installedTerminals().isEmpty, "detects installed terminal applications")
                check(!ExternalAppDetector.installedEditors().isEmpty, "detects installed editor applications")
                let tag = "PaneFlow-smoke-" + UUID().uuidString
                let tagged = fixture.appendingPathComponent("欢迎.txt")
                let nested = fixture.appendingPathComponent("文稿/带标签的文件.txt")
                try Data("tagged fixture".utf8).write(to: nested)
                try FileOperations.setTags([tag], for: tagged)
                try FileOperations.setTags([tag], for: nested)
                restored.refresh(); try await Task.sleep(nanoseconds: 600_000_000)
                restored.showTag(tag); try await Task.sleep(nanoseconds: 600_000_000)
                check(restored.selectedTag == tag && restored.diagnosticURLs.contains(tagged), "tag sidebar search includes tagged item in current directory")
                for _ in 0..<60 where !restored.diagnosticURLs.contains(nested) { try await Task.sleep(nanoseconds: 100_000_000) }
                if restored.diagnosticURLs.contains(nested) { check(true, "Spotlight tag search finds indexed item in another folder") }
                else { records.append("UNVERIFIED Spotlight did not return the newly tagged item in another folder within 6 seconds") }
                restored.navigate(fixture); try await Task.sleep(nanoseconds: 200_000_000)
                check(restored.selectedTag == nil, "navigation exits tag results")
            }
            try await FunctionalRegressionCheck.run(controller, fixture: fixture, check: check)
            try await PathRegressionCheck.run(controller, fixture: fixture, check: check)
            try await SafetyRegressionCheck.run(controller, fixture: fixture, check: check)
            try await FinderViewRegressionCheck.run(controller, fixture: fixture, check: check)
            try await FinderIntegrationRegressionCheck.run(controller, fixture: fixture, check: check)
            try await FinderOpenSearchRegressionCheck.run(controller, fixture: fixture, check: check)
            check(controller.window?.nextResponder === controller && controller.responds(to: NSSelectorFromString("newFolder:")), "window controller responder chain")
            controller.transfer([fixture.appendingPathComponent("project.json")], to: fixture.appendingPathComponent("归档"), move: true)
            while controller.isWorking { try await Task.sleep(nanoseconds: 50_000_000) }
            check(FileManager.default.fileExists(atPath: fixture.appendingPathComponent("归档/project.json").path), "app task moves file")
            controller.undoFile(nil)
            while controller.isWorking { try await Task.sleep(nanoseconds: 50_000_000) }
            check(FileManager.default.fileExists(atPath: fixture.appendingPathComponent("project.json").path), "app task undo restores file")
            controller.active?.navigate(fixture.appendingPathComponent("文稿")); check(controller.active?.currentURL.lastPathComponent == "文稿", "directory navigation")
            controller.active?.goBack(); check(controller.active?.currentURL.standardizedFileURL == fixture.standardizedFileURL, "navigation back")
            controller.newWorkspace(nil); check(controller.state.workspaces.count == 2, "new workspace")
            let workspaceButtons = controller.tabs.arrangedSubviews.compactMap { $0 as? WorkspaceTabButton }.filter { $0.onClose != nil }
            check(workspaceButtons.count == 2, "each workspace has its own close button")
            let closeButton = workspaceButtons.first(where: { $0.closeButton.toolTip == "关闭当前工作区" })?.closeButton
            check(closeButton != nil && closeButton?.isHidden == true, "workspace close button is hidden until hover")
            closeButton?.performClick(nil); check(controller.state.workspaces.count == 1, "workspace closes via embedded button")
            controller.layoutFour(nil); try await Task.sleep(nanoseconds: 400_000_000)
            if controller.panes.count == 4 {
                controller.panes[3].newTab(fixture.appendingPathComponent("文稿"))
                controller.layoutTwo(nil); controller.layoutFour(nil)
                try await Task.sleep(nanoseconds: 300_000_000)
                check(controller.panes.count == 4 && controller.panes[3].tabs.count == 2, "hidden pane tabs survive layout changes")
            }
            check(controller.active?.visibleColumnKeys.contains("modified") == true, "columns restore on wider panes")
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            check(NSImage(contentsOf: Bundle.main.url(forResource: "AppIcon", withExtension: "icns")!)?.isValid == true, "bundled icon decodes")
            check(controller.window?.toolbar?.items.contains(where: { $0.itemIdentifier.rawValue == "view-mode" }) == true, "native toolbar installed")
            controller.toggleSidebar(nil); check(controller.sidebar.isHidden, "sidebar can collapse")
            controller.toggleSidebar(nil); check(!controller.sidebar.isHidden, "sidebar can restore")
            for (appearance, name) in [(NSAppearance.Name.aqua, "app-light.png"), (.darkAqua, "app-dark.png")] {
                controller.window?.appearance = NSAppearance(named: appearance)
                controller.window?.contentView?.needsDisplay = true
                controller.window?.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 250_000_000)
                if let view = controller.window?.contentView?.superview, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try png.write(to: output.appendingPathComponent(name))
                        if appearance == .aqua { try png.write(to: output.appendingPathComponent("app-preview.png")) }
                        check(png.count > 1000, "native snapshot \(name)")
                    }
                }
            }
            controller.window?.appearance = nil
            records.append("window=\(controller.window.map { NSStringFromRect($0.frame) } ?? "nil")")
        } catch { failure = true; records.append("ERROR \(error)") }
        try? records.joined(separator: "\n").write(to: output.appendingPathComponent("ui-smoke.txt"), atomically: true, encoding: .utf8)
        print(records.joined(separator: "\n"))
        if failure { exit(1) } else if !CommandLine.arguments.contains("--keep-open") { NSApp.terminate(nil) }
    }
}

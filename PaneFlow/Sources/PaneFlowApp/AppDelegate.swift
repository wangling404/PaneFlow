import AppKit
import PaneFlowCore

struct PartialFileTaskError: LocalizedError {
    let underlying: Error
    let completed: [String]
    let inverse: [(URL, URL)]
    var errorDescription: String? { "已完成 \(completed.count) 项：\(completed.joined(separator: "、"))\n\(underlying.localizedDescription)" }
}

/// The pasteboard is shared by every window, so its pending move must be shared too.
final class FileClipboard {
    struct Snapshot {
        let urls: [URL]
        let changeCount: Int
        let move: Bool
    }
    static let shared = FileClipboard()
    let pasteboard: NSPasteboard
    private(set) var cutURLs: [URL] = []
    private(set) var clipboardChange = -1
    private var movingChangeCounts = Set<Int>()

    init(pasteboard: NSPasteboard = .general) { self.pasteboard = pasteboard }

    @discardableResult
    func write(_ urls: [URL], cut: Bool) -> Bool {
        guard !urls.isEmpty else { return false }
        pasteboard.clearContents()
        let written = pasteboard.writeObjects(urls as [NSURL])
        cutURLs = written && cut ? urls : []
        clipboardChange = pasteboard.changeCount
        return written
    }

    func snapshot(forceMove: Bool) -> Snapshot {
        for _ in 0..<3 {
            let count = pasteboard.changeCount
            let pendingCut = clipboardChange == count && !cutURLs.isEmpty
            let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            guard pasteboard.changeCount == count else { continue }
            if clipboardChange != count { cutURLs = [] }
            return Snapshot(urls: urls, changeCount: count, move: forceMove || pendingCut)
        }
        // Never associate URLs from one pasteboard generation with another generation.
        return Snapshot(urls: [], changeCount: pasteboard.changeCount, move: false)
    }

    func isMoving(_ snapshot: Snapshot) -> Bool { movingChangeCounts.contains(snapshot.changeCount) }
    func beginMove(_ snapshot: Snapshot) { movingChangeCounts.insert(snapshot.changeCount) }

    func finishMove(_ snapshot: Snapshot, movedURLs: [URL]) {
        movingChangeCounts.remove(snapshot.changeCount)
        // A user may copy something else while the file operation is running.
        guard pasteboard.changeCount == snapshot.changeCount else {
            if clipboardChange == snapshot.changeCount { cutURLs = []; clipboardChange = -1 }
            return
        }
        guard !movedURLs.isEmpty else { return }
        let moved = Set(movedURLs.map { $0.standardizedFileURL })
        let remaining = snapshot.urls.filter { !moved.contains($0.standardizedFileURL) }
        if remaining.isEmpty {
            pasteboard.clearContents(); cutURLs = []; clipboardChange = pasteboard.changeCount
        } else {
            // Keep only the sources that still need moving after a partial failure.
            _ = write(remaining, cut: true)
        }
    }
}

private struct TagRenameFailure: LocalizedError {
    let details: String
    var errorDescription: String? { details }
}

/// Spotlight must gather on the main run loop; filesystem reads and writes happen off it.
@MainActor
private final class IndexedTagSearch {
    private let query = NSMetadataQuery()
    private var token: NSObjectProtocol?
    private var continuation: CheckedContinuation<([URL], Bool), Never>?

    func urls(for tag: String) async -> ([URL], Bool) {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            query.searchScopes = [NSMetadataQueryLocalComputerScope]
            let escaped = tag.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            query.predicate = NSPredicate(fromMetadataQueryString: "kMDItemUserTags == \"\(escaped)\"cdw || kMDItemUserTags == '*'")
                ?? NSPredicate(format: "ANY %K == %@", "kMDItemUserTags", tag)
            token = NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.finish(complete: true) }
            }
            if !query.start() { finish(complete: false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [self] in finish(complete: false) }
        }
    }

    private func finish(complete: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        query.disableUpdates()
        let urls = query.results.compactMap { ($0 as? NSMetadataItem)?.value(forAttribute: NSMetadataItemPathKey) as? String }.map { URL(fileURLWithPath: $0) }
        query.stop()
        if let token { NotificationCenter.default.removeObserver(token) }; token = nil
        continuation.resume(returning: (urls, complete))
    }
}

private enum TagRenameFiles {
    static func run(oldTag: String, newTag: String, indexed: [URL], directories: [URL], recursive: Bool) -> (Int, [String]) {
        let manager = FileManager.default
        var candidates = Set(indexed.map { $0.standardizedFileURL })
        var failures: [String] = []
        for directory in Set(directories.map { $0.standardizedFileURL }) {
            candidates.insert(directory)
            if recursive {
                if let enumerator = manager.enumerator(at: directory, includingPropertiesForKeys: nil, options: [], errorHandler: { url, error in
                    failures.append(url.path + "：" + error.localizedDescription); return true
                }) {
                    for case let url as URL in enumerator { candidates.insert(url.standardizedFileURL) }
                } else { failures.append(directory.path + "：无法读取目录") }
            } else {
                do { candidates.formUnion(try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).map { $0.standardizedFileURL }) }
                catch { failures.append(directory.path + "：" + error.localizedDescription) }
            }
        }
        var changed = 0
        for url in candidates.sorted(by: { $0.path < $1.path }) {
            do { if try TagColorHelper.renameTag(oldTag, to: newTag, on: url) { changed += 1 } }
            catch { failures.append(url.path + "：" + error.localizedDescription) }
        }
        return (changed, failures)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var controllers: [FileWindow] = []
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"), let image = NSImage(contentsOf: url) { NSApp.applicationIconImage = image }
        buildMenu(); newWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        if SmokeCheck.output != nil, let controller = controllers.first { Task { @MainActor in await SmokeCheck.run(controller) } }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if controllers.contains(where: { $0.isWorking }) {
            let alert = NSAlert(); alert.messageText = "文件任务仍在进行"; alert.informativeText = "请等待当前任务完成后退出，避免中断文件操作。"; alert.runModal()
            return .terminateCancel
        }
        return .terminateNow
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    @objc func newWindow(_ sender: Any?) {
        let controller = FileWindow(); controllers.append(controller); controller.showWindow(nil)
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        if controllers.isEmpty { newWindow(nil) }
        for url in urls { controllers.last?.openURL(url) }
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        controllers.forEach { $0.syncFinderTagsFromSystem() }
    }
    func applicationWillTerminate(_ notification: Notification) { controllers.forEach { $0.saveSession() } }
    private func buildMenu() {
        let main = NSMenu()
        func menu(_ title: String, _ items: [(String, String, String, NSEvent.ModifierFlags)]) {
            let root = NSMenuItem(); root.title = title; let sub = NSMenu(title: title)
            for (name, action, key, modifiers) in items {
                if name == "-" { sub.addItem(.separator()); continue }
                let item = NSMenuItem(title: name, action: NSSelectorFromString(action), keyEquivalent: key)
                item.keyEquivalentModifierMask = modifiers
                if action == "newWindow:" { item.target = self }
                sub.addItem(item)
            }
            root.submenu = sub; main.addItem(root)
        }
        let c: NSEvent.ModifierFlags = .command
        menu("PaneFlow", [("关于 PaneFlow", "showAbout:", "", c), ("退出 PaneFlow", "terminate:", "q", c)])
        menu("文件", [
            ("新建窗口", "newWindow:", "n", c),
            ("新建工作区", "newWorkspace:", "t", c),
            ("关闭工作区", "closeWorkspace:", "w", c),
            ("新建窗格标签页", "newPaneTab:", "t", [.command, .option]),
            ("关闭窗格标签页", "closePaneTab:", "w", [.command, .option]),
            ("-", "", "", c),
            ("打开", "openSelectedItems:", "o", c),
            ("新建文件夹", "newFolder:", "n", [.command, .shift]),
            ("新建文件", "newFile:", "n", [.command, .option]),
            ("重命名…", "renameFiles:", "r", c),
            ("制作副本", "duplicateFiles:", "d", c),
            ("移到废纸篓…", "trashFiles:", "\u{8}", c),
            ("显示简介", "showInfo:", "i", c),
            ("压缩为 ZIP…", "zipFiles:", "", c),
            ("SHA-256…", "hashFiles:", "", c)
        ])
        menu("编辑", [
            ("撤销文件操作", "undoFile:", "z", c),
            ("剪切", "cut:", "x", c),
            ("拷贝", "copy:", "c", c),
            ("粘贴", "paste:", "v", c),
            ("移动剪贴板文件到此处", "movePaste:", "v", [.command, .option]),
            ("全选", "selectAll:", "a", c),
            ("编辑标签…", "editTags:", "", c)
        ])
        menu("显示", [
            ("列表视图", "viewModeList:", "1", c),
            ("图标视图", "viewModeIcons:", "2", c),
            ("分栏视图", "viewModeColumns:", "3", c),
            ("画廊视图", "viewModeGallery:", "4", c),
            ("-", "", "", c),
            ("显示隐藏文件", "toggleHidden:", ".", [.command, .shift]),
            ("刷新", "refreshFiles:", "r", [.command, .shift]),
            ("快速查看", "previewFiles:", "y", c),
            ("-", "", "", c),
            ("单窗格", "layoutOne:", "1", [.command, .option]),
            ("双窗格", "layoutTwo:", "2", [.command, .option]),
            ("四窗格（四宫格）", "layoutFour:", "4", [.command, .option]),
            ("将当前布局设为新建工作区默认", "setCurrentLayoutAsDefaultForNewWorkspace:", "", c)
        ])
        menu("前往", [
            ("前往文件夹…", "goToFolder:", "g", [.command, .shift]),
            ("上一层", "goUp:", "\u{f700}", c),
            ("返回", "goBack:", "[", c),
            ("前进", "goForward:", "]", c),
            ("在终端打开", "openTerminal:", "t", [.control, .option]),
            ("在编辑器打开", "openEditor:", "e", [.control, .option]),
            ("选择其他编辑器打开…", "openEditorChoose:", "", c),
            ("在访达中打开…", "revealInFinder:", "", c),
            ("设为默认文件夹打开应用（默认用 PaneFlow 打开）", "toggleDefaultFolderApp:", "", c),
            ("拷贝文件路径", "copyCurrentPath:", "c", [.command, .option]),
            ("连接系统共享…", "connectServer:", "k", c),
            ("聚焦搜索…", "spotlightSearch:", "f", [.command, .shift])
        ])
        menu("工具", [
            ("加入暂存架", "stashFiles:", "s", [.command, .shift]),
            ("查看暂存架", "showStash:", "s", [.command, .option]),
            ("保存/重命名工作区", "saveWorkspace:", "s", c),
            ("添加当前位置到收藏", "addFavorite:", "", c),
            ("新建/查找标签…", "addTagFilter:", "", c),
            ("任务记录", "showTasks:", "", c)
        ])
        menu("窗口", [("最小化", "performMiniaturize:", "m", c), ("缩放", "performZoom:", "", c)])
        NSApp.mainMenu = main
    }
}

struct WorkspaceState: Codable {
    var name: String
    var layout: Int
    var paths: [String]
    var paneTabs: [[PaneTabState]]? = nil
    var paneSelected: [Int]? = nil
}
struct SessionState: Codable {
    var workspaces: [WorkspaceState]
    var selected: Int
    var favorites: [String]
    var stash: [String]
    var customTags: [String]? = nil
    var removedTags: [String]? = nil
    var defaultLayout: Int? = nil
}

final class TopAlignedStack: NSStackView { override var isFlipped: Bool { true } }

final class FileWindow: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    // Twelve window layouts for arranging browser panes.
    static let layouts: [[Int]] = [[1], [1, 1], [2], [1, 1, 1], [3], [2, 2], [1, 2], [2, 1], [1, 1, 1, 1], [4], [1, 3], [3, 1]]
    static let layoutNames = ["单窗格", "左右双栏", "上下双栏", "三列", "三行", "四宫格", "左一右二", "左二右一", "四列", "四行", "左一右三", "左三右一"]
    var state: SessionState
    var panes: [BrowserPane] = []
    weak var active: BrowserPane?
    let root = NSView(), body = BorderlessSplitView(), gridHost = RoundedGridContainerView()
    let sidebar = SourceSidebar()
    let tabs = NSStackView()
    let defaultLayoutButton = NSButton()
    let activePaneIndicatorLabel = NSTextField(labelWithString: "")

    var defaultWorkspaceLayout: Int {
        get {
            if let explicit = state.defaultLayout, Self.layouts.indices.contains(explicit) {
                return explicit
            }
            if let stored = SmokeCheck.preferences.object(forKey: "default.workspace.layout") as? Int,
               Self.layouts.indices.contains(stored) {
                return stored
            }
            return 5 // 默认四宫格 (2×2)，用户可在顶部工作区栏或布局菜单随时修改
        }
        set {
            let clamped = min(max(newValue, 0), Self.layouts.count - 1)
            state.defaultLayout = clamped
            SmokeCheck.preferences.set(clamped, forKey: "default.workspace.layout")
            updateDefaultLayoutButtonTitle()
            saveSession()
            updateToolbarState()
        }
    }

    func updateDefaultLayoutButtonTitle() {
        let idx = defaultWorkspaceLayout
        let name = Self.layoutNames[idx]
        defaultLayoutButton.title = " 新建默认：\(name) ▾"
        defaultLayoutButton.image = NSImage(systemSymbolName: Self.layoutSymbols[idx], accessibilityDescription: "新建工作区默认布局")
        defaultLayoutButton.toolTip = "点击设置「+ 新建」工作区时的默认分栏布局（当前默认：\(name)）"
    }

    @objc func showDefaultWorkspaceLayoutPopup(_ sender: NSButton) {
        let menu = buildDefaultWorkspaceLayoutMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }
    let footer = NSTextField(labelWithString: "就绪")
    weak var toolbarSearch: NSSearchField?
    weak var viewModeControl: NSSegmentedControl?
    weak var layoutToolbar: NSMenuToolbarItem?
    weak var terminalToolbar: NSMenuToolbarItem?
    weak var editorToolbar: NSMenuToolbarItem?
    let layoutPicker = NSPopUpButton()
    var logs: [String] = []
    var undoStack: [[FileUndoItem]] = []
    var isWorking = false
    let clipboard: FileClipboard
    private(set) var lastTaskError: Error?
    var taskErrorHandler: ((String, Error) -> Void)?
    var discoveredTags = Set<String>()
    var monitor: Any?
    var searchQuery: NSMetadataQuery?
    var searchToken: NSObjectProtocol?
    var finderTagQuery: NSMetadataQuery?
    var finderTagToken: NSObjectProtocol?
    var searchPanel: NSPanel?
    override init(window: NSWindow?) { fatalError("Use init()") }
    convenience init() { self.init(clipboard: .shared) }
    init(clipboard: FileClipboard) {
        self.clipboard = clipboard
        if let data = SmokeCheck.preferences.data(forKey: "session.v1"), let saved = try? JSONDecoder().decode(SessionState.self, from: data), !saved.workspaces.isEmpty {
            state = saved; state.selected = min(max(0, saved.selected), saved.workspaces.count - 1)
        } else {
            let home = SmokeCheck.output?.path ?? FileManager.default.homeDirectoryForCurrentUser.path
            state = SessionState(workspaces: [WorkspaceState(name: "日常文件", layout: 1, paths: [home, SmokeCheck.output == nil ? home + "/Downloads" : home])], selected: 0, favorites: [], stash: [])
        }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: min(1320, screen.width - 80), height: min(800, screen.height - 120)), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        win.title = "PaneFlow"; win.minSize = NSSize(width: 900, height: 560); win.center()
        super.init(window: win); win.delegate = self; win.nextResponder = self
        buildUI(); buildWorkspace()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.window?.isKeyWindow == true else { return event }
            if event.keyCode == 48, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
               !(self.window?.firstResponder is NSTextView) {
                if let current = self.active, let index = self.panes.firstIndex(where: { $0 === current }), !self.panes.isEmpty {
                    let next = self.panes[(index + 1) % self.panes.count]; self.activate(next); next.focusFiles()
                    return nil
                }
            }
            if event.modifierFlags.intersection([.command, .control, .option]) == [.control],
               let chars = event.charactersIgnoringModifiers,
               let num = Int(chars), num >= 1, num <= self.panes.count {
                let targetPane = self.panes[num - 1]
                self.activate(targetPane); targetPane.focusFiles()
                return nil
            }
            return event
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let monitor = monitor { NSEvent.removeMonitor(monitor) }; stopSearch() }

    func buildUI() {
        root.autoresizingMask = [.width, .height]
        window!.contentView = root
        configureToolbar()

        let workspaceBar = NSView()
        let workspaceLabel = NSTextField(labelWithString: "工作区")
        workspaceLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        workspaceLabel.textColor = .secondaryLabelColor
        tabs.orientation = .horizontal; tabs.spacing = 4; tabs.alignment = .centerY
        let add = NSButton(title: " 新建", image: NSImage(systemSymbolName: "plus", accessibilityDescription: "新建工作区")!, target: self, action: #selector(newWorkspace(_:)))
        add.imagePosition = .imageLeading
        add.isBordered = false; add.bezelStyle = .inline
        add.font = .systemFont(ofSize: 11, weight: .medium)
        add.contentTintColor = .secondaryLabelColor
        add.toolTip = "新建工作区 ⌘T（按右侧设置的默认布局创建）"

        defaultLayoutButton.target = self
        defaultLayoutButton.action = #selector(showDefaultWorkspaceLayoutPopup(_:))
        defaultLayoutButton.imagePosition = .imageLeading
        defaultLayoutButton.isBordered = false
        defaultLayoutButton.bezelStyle = .inline
        defaultLayoutButton.font = .systemFont(ofSize: 11, weight: .regular)
        defaultLayoutButton.contentTintColor = .tertiaryLabelColor
        defaultLayoutButton.wantsLayer = true
        defaultLayoutButton.layer?.cornerRadius = 5
        defaultLayoutButton.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.04).cgColor
        updateDefaultLayoutButtonTitle()

        let fill = NSView(); fill.setContentHuggingPriority(.defaultLow, for: .horizontal)
        activePaneIndicatorLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        activePaneIndicatorLabel.textColor = .secondaryLabelColor
        activePaneIndicatorLabel.setContentHuggingPriority(.required, for: .horizontal)
        let workspaceStack = NSStackView(views: [workspaceLabel, tabs, add, defaultLayoutButton, fill, activePaneIndicatorLabel])
        workspaceStack.spacing = 8; workspaceStack.translatesAutoresizingMaskIntoConstraints = false
        workspaceBar.addSubview(workspaceStack)
        NSLayoutConstraint.activate([
            workspaceStack.leadingAnchor.constraint(equalTo: workspaceBar.leadingAnchor, constant: 16),
            workspaceStack.trailingAnchor.constraint(equalTo: workspaceBar.trailingAnchor, constant: -16),
            workspaceStack.centerYAnchor.constraint(equalTo: workspaceBar.centerYAnchor)
        ])
        layoutPicker.addItems(withTitles: Self.layoutNames)
        layoutPicker.target = self; layoutPicker.action = #selector(changeLayout(_:))

        sidebar.wantsLayer = true
        sidebar.layer?.cornerRadius = 14
        sidebar.layer?.cornerCurve = .continuous
        sidebar.layer?.masksToBounds = true
        sidebar.layer?.borderWidth = 1
        sidebar.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor

        body.isVertical = true; body.dividerStyle = .thin; body.customDividerThickness = 8
        body.addArrangedSubview(sidebar); body.addArrangedSubview(gridHost)
        sidebar.widthAnchor.constraint(greaterThanOrEqualToConstant: 185).isActive = true
        sidebar.widthAnchor.constraint(lessThanOrEqualToConstant: 265).isActive = true
        gridHost.widthAnchor.constraint(greaterThanOrEqualToConstant: 600).isActive = true

        sidebar.onSelect = { [weak self] item in
            guard let self else { return }
            if let tag = item.tagName { self.active?.showTag(tag) }
            else if let path = item.path { self.active?.navigate(URL(fileURLWithPath: path)) }
            else if let action = item.action { _ = self.perform(NSSelectorFromString(action), with: nil) }
        }
        sidebar.onOpenInNewTab = { [weak self] item in
            guard let self, let pane = self.active else { return }
            if let path = item.path {
                pane.newTab(URL(fileURLWithPath: path))
            } else if let tag = item.tagName {
                pane.newTab()
                pane.showTag(tag)
            }
        }
        sidebar.onRemoveFavorite = { [weak self] path in
            guard let self else { return }
            self.state.favorites.removeAll { $0 == path }
            self.saveSession(); self.rebuildSidebar()
        }
        sidebar.onOpenTerminalAtPath = { [weak self] path in
            self?.openTerminal(at: URL(fileURLWithPath: path))
        }
        sidebar.onOpenEditorAtPath = { [weak self] path in
            self?.openEditor(targets: [URL(fileURLWithPath: path)])
        }
        sidebar.onAddTag = { [weak self] in
            self?.addTagFilter(nil)
        }
        sidebar.onRenameTag = { [weak self] oldTag in
            self?.renameTagInSidebar(oldTag)
        }
        sidebar.onRemoveTag = { [weak self] tag in
            self?.removeTagFromSidebar(tag)
        }
        sidebar.onDropToTag = { [weak self] urls, tag in
            guard let self else { return }
            self.mutate("为 \(urls.count) 项添加「\(tag)」标签") {
                for url in urls {
                    var current = (try? url.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
                    if !current.contains(tag) { current.append(tag) }
                    try TagColorHelper.applyTagsWithFinderColors(current, to: url)
                }
                return []
            }
        }
        sidebar.onDropToFolder = { [weak self] urls, folderURL, move in
            self?.transfer(urls, to: folderURL, move: move)
        }

        footer.font = .systemFont(ofSize: 11); footer.textColor = .secondaryLabelColor
        footer.lineBreakMode = .byTruncatingMiddle
        let status = NSStackView(views: [footer]); status.edgeInsets = NSEdgeInsets(top: 5, left: 14, bottom: 5, right: 14)
        for child in [workspaceBar, body, status] {
            child.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(child)
        }
        NSLayoutConstraint.activate([
            workspaceBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            workspaceBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            workspaceBar.topAnchor.constraint(equalTo: root.topAnchor), workspaceBar.heightAnchor.constraint(equalToConstant: 36),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            body.topAnchor.constraint(equalTo: workspaceBar.bottomAnchor, constant: 2),
            body.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -2),
            status.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: root.bottomAnchor), status.heightAnchor.constraint(equalToConstant: 25)
        ])
        rebuildSidebar()
        syncFinderTagsFromSystem()
        DispatchQueue.main.async { [weak self] in self?.body.setPosition(218, ofDividerAt: 0) }
    }

    func syncFinderTagsFromSystem() {
        finderTagQuery?.stop()
        if let token = finderTagToken { NotificationCenter.default.removeObserver(token) }
        let isSmoke = SmokeCheck.output != nil
        let seedDirs: [URL] = {
            if isSmoke { return [] }
            let home = FileManager.default.homeDirectoryForCurrentUser
            var dirs: [URL] = [
                home.appendingPathComponent("Documents"),
                home.appendingPathComponent("Desktop"),
                home.appendingPathComponent("Downloads")
            ]
            for fav in state.favorites { dirs.append(URL(fileURLWithPath: fav)) }
            for ws in state.workspaces {
                for p in ws.paths where !p.isEmpty { dirs.append(URL(fileURLWithPath: p)) }
            }
            return dirs
        }()
        if !seedDirs.isEmpty {
            Task.detached(priority: .utility) {
                var discovered = Set<String>()
                let fm = FileManager.default
                var seenDirs = Set<String>()
                for rootDir in seedDirs {
                    let rootKey = rootDir.resolvingSymlinksInPath().standardizedFileURL.path
                    guard seenDirs.insert(rootKey).inserted else { continue }
                    for name in TagColorHelper.harvestFinderTags(from: rootDir) where !name.hasPrefix("PaneFlow-smoke-") {
                        discovered.insert(name)
                    }
                    guard let level1 = try? fm.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .tagNamesKey], options: [.skipsHiddenFiles]) else { continue }
                    for child1 in level1.prefix(200) {
                        for name in TagColorHelper.harvestFinderTags(from: child1) where !name.hasPrefix("PaneFlow-smoke-") {
                            discovered.insert(name)
                        }
                        if let v = try? child1.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]),
                           v.isDirectory == true, v.isPackage != true, v.isSymbolicLink != true,
                           let level2 = try? fm.contentsOfDirectory(at: child1, includingPropertiesForKeys: [.tagNamesKey], options: [.skipsHiddenFiles]) {
                            for child2 in level2.prefix(200) {
                                for name in TagColorHelper.harvestFinderTags(from: child2) where !name.hasPrefix("PaneFlow-smoke-") {
                                    discovered.insert(name)
                                }
                            }
                        }
                    }
                }
                let finalDiscovered = discovered
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.discoveredTags.formUnion(finalDiscovered)
                    self.rebuildSidebar()
                    for pane in self.panes {
                        if pane.selectedTag != nil { pane.refresh() }
                        else { pane.view.needsDisplay = true }
                    }
                }
            }
        }
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryLocalComputerScope]
        query.predicate = NSPredicate(fromMetadataQueryString: "kMDItemUserTags == '*'") ?? NSPredicate(format: "%K LIKE '*'", "kMDItemUserTags")
        finderTagQuery = query
        finderTagToken = NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main) { [weak self, weak query] _ in
            guard let self, let query else { return }
            query.disableUpdates()
            let urls = query.results.prefix(1500).compactMap { item -> URL? in
                guard let md = item as? NSMetadataItem else { return nil }
                if let path = md.value(forAttribute: NSMetadataItemPathKey) as? String {
                    return URL(fileURLWithPath: path)
                }
                return md.value(forAttribute: NSMetadataItemURLKey) as? URL
            }
            query.stop()
            Task.detached(priority: .utility) {
                var allNames = Set<String>()
                for url in urls {
                    let names = TagColorHelper.harvestFinderTags(from: url)
                    for name in names where !name.hasPrefix("PaneFlow-smoke-") {
                        allNames.insert(name)
                    }
                }
                let finalNames = allNames
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.discoveredTags.formUnion(finalNames)
                    self.rebuildSidebar()
                    for pane in self.panes {
                        if pane.selectedTag != nil { pane.refresh() }
                        else { pane.view.needsDisplay = true }
                    }
                }
            }
        }
        _ = query.start()
        rebuildSidebar()
    }

    func button(_ name: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: name, target: self, action: action)
        b.bezelStyle = .recessed; b.setButtonType(.pushOnPushOff)
        b.font = .systemFont(ofSize: 12, weight: .medium)
        return b
    }
    func clear(_ stack: NSStackView) {
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
    }

    func rebuildSidebar() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var items = [SidebarItem(title: "常用位置", isGroup: true)]
        for (title, symbol, path) in [
            ("个人目录", "house", home),
            ("下载", "arrow.down.circle", home + "/Downloads"),
            ("桌面", "desktopcomputer", home + "/Desktop"),
            ("文稿", "doc", home + "/Documents"),
            ("应用程序", "app.dashed", "/Applications"),
            ("iCloud Drive", "icloud", home + "/Library/Mobile Documents/com~apple~CloudDocs")
        ] { items.append(SidebarItem(title: title, symbol: symbol, path: path)) }
        items.append(SidebarItem(title: "收藏", isGroup: true))
        state.favorites.forEach { items.append(SidebarItem(title: URL(fileURLWithPath: $0).lastPathComponent, symbol: "folder", path: $0, isFavorite: true)) }
        items.append(SidebarItem(title: "添加当前文件夹", symbol: "plus", action: "addFavorite:"))
        items.append(SidebarItem(title: "标签", isGroup: true))
        let removed = Set(state.removedTags ?? [])
        let favoriteTags = TagColorHelper.finderSidebarTags()
        let standardNames = TagColorHelper.standardTags.map(\.name)
        var tagNames: [String] = []
        for tag in favoriteTags + (state.customTags ?? []) + discoveredTags.sorted() + standardNames where !tag.isEmpty && !removed.contains(tag) && !tagNames.contains(tag) {
            if SmokeCheck.output == nil && tag.hasPrefix("PaneFlow-smoke-") { continue }
            tagNames.append(tag)
        }
        for tag in tagNames { items.append(SidebarItem(title: tag, symbol: "circle.fill", tagName: tag)) }
        items.append(SidebarItem(title: "新建/查找标签…", symbol: "plus.circle", action: "addTagFilter:"))
        items.append(SidebarItem(title: "位置与工具", isGroup: true))
        items += [
            SidebarItem(title: "卷与共享", symbol: "externaldrive", path: "/Volumes"),
            SidebarItem(title: "连接服务器", symbol: "network", action: "connectServer:"),
            SidebarItem(title: "暂存架", symbol: "tray", action: "showStash:"),
            SidebarItem(title: "任务记录", symbol: "checklist", action: "showTasks:")
        ]
        sidebar.reload(items, selectedPath: active?.currentURL.path)
        if let tag = active?.selectedTag { sidebar.selectTag(tag) }
    }

    func snapshot() {
        guard state.workspaces.indices.contains(state.selected) else { return }
        var workspace = state.workspaces[state.selected]
        var paths = workspace.paths
        var allTabs = workspace.paneTabs ?? []
        var selections = workspace.paneSelected ?? []
        for (index, pane) in panes.enumerated() {
            while paths.count <= index { paths.append("") }
            while allTabs.count <= index { allTabs.append([]) }
            while selections.count <= index { selections.append(0) }
            paths[index] = pane.currentURL.path
            allTabs[index] = pane.tabSnapshot()
            selections[index] = pane.selectedTab
        }
        workspace.paths = paths; workspace.paneTabs = allTabs; workspace.paneSelected = selections
        state.workspaces[state.selected] = workspace
    }
    func saveSession() { snapshot(); if let data = try? JSONEncoder().encode(state) { SmokeCheck.preferences.set(data, forKey: "session.v1") } }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isWorking { message("文件任务仍在进行", "请等待任务完成后关闭窗口。"); return false }
        return true
    }
    func windowWillClose(_ notification: Notification) { saveSession(); stopSearch(); undoStack.removeAll(); lastTaskError = nil }

    func buildWorkspace() {
        panes.removeAll(); active = nil; gridHost.subviews.forEach { $0.removeFromSuperview() }; clear(tabs)
        for (i, workspace) in state.workspaces.enumerated() {
            let b = WorkspaceTabButton(title: " " + workspace.name, target: self, action: #selector(switchWorkspace(_:)))
            b.image = NSImage(systemSymbolName: i == state.selected ? "rectangle.grid.2x2.fill" : "rectangle.grid.2x2", accessibilityDescription: nil)
            b.imagePosition = .imageLeading
            b.tag = i; b.state = i == state.selected ? .on : .off
            b.font = .systemFont(ofSize: 12, weight: i == state.selected ? .semibold : .medium)
            b.toolTip = "双击重命名工作区；鼠标悬停点击 × 或中键关闭工作区；右键更多操作"
            b.onRename = { [weak self] in self?.renameWorkspace(at: i) }
            b.onDuplicate = { [weak self] in self?.duplicateWorkspace(at: i) }
            b.onNewWorkspace = { [weak self] in self?.newWorkspace(nil) }
            b.onBuildDefaultLayoutSubmenu = { [weak self] in self?.buildDefaultWorkspaceLayoutMenu() ?? NSMenu() }
            if state.workspaces.count > 1 {
                b.closeButton.toolTip = i == state.selected ? "关闭当前工作区" : "关闭工作区「\(workspace.name)」"
                b.onClose = { [weak self] in self?.closeWorkspace(at: i) }
                b.onCloseOthers = { [weak self] in self?.closeOtherWorkspaces(keeping: i) }
            } else {
                b.onClose = nil
                b.onCloseOthers = nil
            }
            tabs.addArrangedSubview(b)
        }
        let workspace = state.workspaces[state.selected]
        let layout = min(max(workspace.layout, 0), Self.layouts.count - 1)
        layoutPicker.selectItem(at: layout)
        let totalCount = Self.layouts[layout].reduce(0, +)
        let outer = BorderlessSplitView(); outer.isVertical = true; outer.dividerStyle = .thin; outer.translatesAutoresizingMaskIntoConstraints = false; gridHost.addSubview(outer)
        NSLayoutConstraint.activate([
            outer.leadingAnchor.constraint(equalTo: gridHost.leadingAnchor, constant: 4),
            outer.trailingAnchor.constraint(equalTo: gridHost.trailingAnchor, constant: -4),
            outer.topAnchor.constraint(equalTo: gridHost.topAnchor, constant: 4),
            outer.bottomAnchor.constraint(equalTo: gridHost.bottomAnchor, constant: -4)
        ])
        var index = 0
        for rows in Self.layouts[layout] {
            let column = BorderlessSplitView(); column.isVertical = false; column.dividerStyle = .thin; outer.addArrangedSubview(column)
            for _ in 0..<rows {
                let path = index < workspace.paths.count ? workspace.paths[index] : (SmokeCheck.output?.appendingPathComponent("fixture").path ?? FileManager.default.homeDirectoryForCurrentUser.path)
                let savedTabs = workspace.paneTabs.flatMap { index < $0.count ? $0[index] : nil }
                let savedSelection = workspace.paneSelected.flatMap { index < $0.count ? $0[index] : nil } ?? 0
                let pane = BrowserPane(url: URL(fileURLWithPath: path), tabs: savedTabs, selectedTab: savedSelection)
                pane.filePasteboard = clipboard.pasteboard
                pane.setPanePosition(index: index, total: totalCount)
                panes.append(pane); index += 1
                pane.onActivate = { [weak self] p in self?.activate(p) }
                pane.onTabsChanged = { [weak self] in self?.saveSession() }
                pane.onTagsDiscovered = { [weak self] tags in
                    guard let self else { return }
                    let old = self.discoveredTags.count
                    self.discoveredTags.formUnion(tags)
                    if self.discoveredTags.count != old { self.rebuildSidebar() }
                }
                pane.onDirectoryChange = { [weak self, weak pane] url in
                    guard let self, let pane else { return }
                    self.saveSession()
                    if self.active === pane {
                        if let tag = pane.selectedTag { self.sidebar.selectTag(tag) }
                        else { self.sidebar.select(path: url.path) }
                        self.updateToolbarState()
                        self.updateActivePaneSummary()
                    }
                }
                pane.onAction = { [weak self] action, p in self?.activate(p); self?.perform(action, pane: p) }
                pane.onDropURLs = { [weak self] urls, destination, move in self?.transfer(urls, to: destination, move: move) }
                pane.onContextOperationNotice = { [weak self] message in self?.footer.stringValue = message }
                column.addArrangedSubview(pane.view)
            }
        }
        if let pane = panes.first { activate(pane) }
        window?.contentView?.layoutSubtreeIfNeeded()
        outer.adjustSubviews()
        let groups = outer.arrangedSubviews.count
        if groups > 1 { for i in 1..<groups { outer.setPosition(outer.bounds.width * CGFloat(i) / CGFloat(groups), ofDividerAt: i - 1) } }
        for column in outer.arrangedSubviews.compactMap({ $0 as? NSSplitView }) {
            column.adjustSubviews(); let count = column.arrangedSubviews.count
            if count > 1 { for i in 1..<count { column.setPosition(column.bounds.height * CGFloat(i) / CGFloat(count), ofDividerAt: i - 1) } }
        }
        DispatchQueue.main.async { [weak self] in self?.equalizePanels() }
        updateToolbarState()
        updateActivePaneSummary()
        saveSession()
    }

    func equalizePanels() {
        window?.contentView?.layoutSubtreeIfNeeded()
        guard let outer = gridHost.subviews.first as? NSSplitView else { return }
        let count = outer.arrangedSubviews.count
        if count > 1 { for i in 1..<count { outer.setPosition(outer.bounds.width * CGFloat(i) / CGFloat(count), ofDividerAt: i - 1) } }
        for column in outer.arrangedSubviews.compactMap({ $0 as? NSSplitView }) {
            let n = column.arrangedSubviews.count
            if n > 1 { for i in 1..<n { column.setPosition(column.bounds.height * CGFloat(i) / CGFloat(n), ofDividerAt: i - 1) } }
        }
    }
    func windowDidResize(_ notification: Notification) { equalizePanels() }

    func activate(_ pane: BrowserPane) {
        active = pane
        for (idx, p) in panes.enumerated() {
            p.setPanePosition(index: idx, total: panes.count)
            p.setActive(p === pane)
        }
        if let tag = pane.selectedTag { sidebar.selectTag(tag) } else { sidebar.select(path: pane.currentURL.path) }
        updateToolbarState()
        updateActivePaneSummary()
    }

    func updateActivePaneSummary() {
        guard state.workspaces.indices.contains(state.selected) else { return }
        let layoutIdx = min(max(state.workspaces[state.selected].layout, 0), Self.layoutNames.count - 1)
        let layoutName = Self.layoutNames[layoutIdx]
        if let active, let idx = panes.firstIndex(where: { $0 === active }) {
            let displayURL = active.displayedAddressURL
            let folder = displayURL.lastPathComponent.isEmpty ? "/" : displayURL.lastPathComponent
            activePaneIndicatorLabel.stringValue = panes.count > 1
                ? "布局：\(layoutName) · 当前栏目：第 \(idx + 1)/\(panes.count) 栏（\(folder)）"
                : "布局：\(layoutName) · 当前目录：\(folder)"
        } else {
            activePaneIndicatorLabel.stringValue = "布局：\(layoutName)"
        }
    }

    @objc func sidebarGo(_ sender: NSButton) { if let path = sender.identifier?.rawValue { active?.navigate(URL(fileURLWithPath: path)) } }
    @objc func switchWorkspace(_ sender: NSButton) { snapshot(); state.selected = sender.tag; buildWorkspace() }
    @objc func changeLayout(_ sender: NSPopUpButton) { snapshot(); state.workspaces[state.selected].layout = sender.indexOfSelectedItem; buildWorkspace() }
    @objc func viewModeList(_ sender: Any?) { active?.setViewMode(0); updateToolbarState() }
    @objc func viewModeIcons(_ sender: Any?) { active?.setViewMode(1); updateToolbarState() }
    @objc func viewModeColumns(_ sender: Any?) { active?.setViewMode(2); updateToolbarState() }
    @objc func viewModeGallery(_ sender: Any?) { active?.setViewMode(3); updateToolbarState() }
    @objc func openSelectedItems(_ sender: Any?) { active?.openSelected() }

    @objc func layoutOne(_ sender: Any?) { layoutPicker.selectItem(at: 0); changeLayout(layoutPicker) }
    @objc func layoutTwo(_ sender: Any?) { layoutPicker.selectItem(at: 1); changeLayout(layoutPicker) }
    @objc func layoutFour(_ sender: Any?) { layoutPicker.selectItem(at: 5); changeLayout(layoutPicker) }
    @objc func newWorkspace(_ sender: Any?) {
        createNewWorkspace(withLayout: defaultWorkspaceLayout)
    }
    func createNewWorkspace(withLayout layoutIndex: Int) {
        snapshot()
        let layout = min(max(layoutIndex, 0), Self.layouts.count - 1)
        let paneCount = max(1, Self.layouts[layout].reduce(0, +))
        let basePath = active?.currentURL.path ?? NSHomeDirectory()
        let initialPaths = Array(repeating: basePath, count: paneCount)
        state.workspaces.append(WorkspaceState(name: "工作区 \(state.workspaces.count + 1)", layout: layout, paths: initialPaths))
        state.selected = state.workspaces.count - 1
        buildWorkspace()
    }
    func duplicateWorkspace(at index: Int) {
        guard state.workspaces.indices.contains(index) else { return }
        snapshot()
        var copy = state.workspaces[index]
        copy.name = copy.name + " 副本"
        let target = min(index + 1, state.workspaces.count)
        state.workspaces.insert(copy, at: target)
        state.selected = target
        buildWorkspace()
    }
    func closeOtherWorkspaces(keeping index: Int) {
        guard state.workspaces.indices.contains(index), state.workspaces.count > 1 else { return }
        snapshot()
        let kept = state.workspaces[index]
        state.workspaces = [kept]
        state.selected = 0
        buildWorkspace()
    }
    @objc func closeWorkspace(_ sender: Any?) {
        if state.workspaces.count == 1 { window?.performClose(nil) }
        else { closeWorkspace(at: state.selected) }
    }
    @objc func closeWorkspaceAtButton(_ sender: NSButton) {
        closeWorkspace(at: sender.tag)
    }
    func closeWorkspace(at index: Int) {
        guard state.workspaces.count > 1, state.workspaces.indices.contains(index) else { return }
        snapshot(); state.workspaces.remove(at: index)
        if index < state.selected { state.selected -= 1 }
        else if index == state.selected { state.selected = min(index, state.workspaces.count - 1) }
        buildWorkspace()
    }
    func renameWorkspace(at index: Int) {
        guard state.workspaces.indices.contains(index), let name = prompt("工作区名称", value: state.workspaces[index].name), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        snapshot(); state.workspaces[index].name = name; buildWorkspace()
    }
    @objc func newPaneTab(_ sender: Any?) { active?.newTab() }
    @objc func closePaneTab(_ sender: Any?) { if let pane = active { pane.closeTab(pane.selectedTab) } }
    @objc func copyCurrentPath(_ sender: Any?) {
        copyCurrentPath(to: .general)
    }
    func copyCurrentPath(to pasteboard: NSPasteboard) {
        guard let pane = active else { return }; let urls = pane.selectedURLs
        let paths = urls.isEmpty ? [pane.displayedAddressURL.path] : urls.map(\.path)
        pasteboard.clearContents(); pasteboard.setString(paths.joined(separator: "\n"), forType: .string)
        footer.stringValue = "✓ 已拷贝\(paths.count == 1 ? "路径：\(paths[0])" : " \(paths.count) 个路径")"
    }
    @objc func saveWorkspace(_ sender: Any?) {
        if let name = prompt("工作区名称", value: state.workspaces[state.selected].name) {
            state.workspaces[state.selected].name = name; saveSession(); buildWorkspace()
        }
    }
    @objc func addTagFilter(_ sender: Any?) {
        guard let tag = prompt("新建 / 查找标签", message: "输入标签名称（将同步添加到左侧栏与访达边栏，并按此标签筛选文件）：")?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty else { return }
        var custom = state.customTags ?? []; if !custom.contains(tag) { custom.append(tag) }; state.customTags = custom
        var removed = state.removedTags ?? []; removed.removeAll { $0 == tag }; state.removedTags = removed
        TagColorHelper.syncTagChangeToFinder(add: tag)
        active?.showTag(tag); saveSession(); rebuildSidebar()
    }
    func renameTagInSidebar(_ oldTag: String) {
        guard let newTag = prompt("重命名标签", value: oldTag, message: "输入新的标签名称：")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !newTag.isEmpty, newTag != oldTag else { return }
        renameTag(oldTag, to: newTag)
    }

    func renameTag(_ oldTag: String, to newTag: String, searchScopes: [URL]? = nil) {
        let newTag = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newTag.isEmpty, newTag != oldTag else { return }
        let windows = registeredWindowsIncludingSelf()
        let openDirectories = windows.flatMap { controller in
            controller.panes.flatMap { $0.tabSnapshot().map { URL(fileURLWithPath: $0.path) } }
                + controller.state.workspaces.flatMap { workspace in
                    workspace.paths.map { URL(fileURLWithPath: $0) }
                        + (workspace.paneTabs ?? []).flatMap { $0.map { URL(fileURLWithPath: $0.path) } }
                }
        }
        let scopeDescription = searchScopes == nil ? "Spotlight 索引及已打开目录" : "指定目录及其子目录"
        var changedCount = 0
        runTask("重命名标签", operation: {
            let (indexed, indexComplete) = searchScopes == nil ? await IndexedTagSearch().urls(for: oldTag) : ([], true)
            let report = await Task.detached(priority: .utility) {
                TagRenameFiles.run(oldTag: oldTag, newTag: newTag, indexed: indexed, directories: searchScopes ?? openDirectories, recursive: searchScopes != nil)
            }.value
            changedCount = report.0
            let complete = indexComplete && report.1.isEmpty
            if complete || changedCount > 0 { self.updateSidebarAfterTagRename(oldTag, to: newTag, removeOld: complete) }
            if !complete {
                let reason = (!indexComplete ? "Spotlight 未完成检索；未检索的文件可能仍使用旧标签。\n" : "")
                    + report.1.prefix(20).joined(separator: "\n")
                    + (report.1.count > 20 ? "\n另有 \(report.1.count - 20) 项失败，未隐藏旧标签。" : "")
                throw TagRenameFailure(details: "在\(scopeDescription)中已更新 \(changedCount) 项，旧标签入口保留，便于重试。\n" + reason)
            }
            return []
        }, completion: { [weak self] result in
            if case .success = result {
                self?.footer.stringValue = "✓ 已在\(scopeDescription)中将 \(changedCount) 项更新为「\(newTag)」" + (searchScopes == nil ? "；未索引且未打开目录中的文件未检索" : "")
            }
        })
    }

    private func registeredWindowsIncludingSelf() -> [FileWindow] {
        var windows = (NSApp.delegate as? AppDelegate)?.controllers ?? []
        if !windows.contains(where: { $0 === self }) { windows.append(self) }
        return windows
    }

    private func updateSidebarAfterTagRename(_ oldTag: String, to newTag: String, removeOld: Bool) {
        if TagColorHelper.finderColorCode(for: newTag) == nil, let code = TagColorHelper.finderColorCode(for: oldTag) {
            TagColorHelper.recordFinderColorCode(code, for: newTag)
        }
        TagColorHelper.syncTagChangeToFinder(add: newTag, remove: removeOld ? oldTag : nil)
        for controller in registeredWindowsIncludingSelf() {
            var custom = controller.state.customTags ?? []
            if removeOld { custom.removeAll { $0 == oldTag } }
            if !custom.contains(newTag) { custom.append(newTag) }
            controller.state.customTags = custom
            var removed = controller.state.removedTags ?? []
            if removeOld && !removed.contains(oldTag) { removed.append(oldTag) }
            removed.removeAll { $0 == newTag }
            controller.state.removedTags = removed
            if removeOld { controller.discoveredTags.remove(oldTag) }
            controller.discoveredTags.insert(newTag)
            if removeOld {
                // Inactive workspaces are persisted without live BrowserPane instances.
                for workspaceIndex in controller.state.workspaces.indices {
                    guard var paneTabs = controller.state.workspaces[workspaceIndex].paneTabs else { continue }
                    for paneIndex in paneTabs.indices {
                        for tabIndex in paneTabs[paneIndex].indices where paneTabs[paneIndex][tabIndex].tag == oldTag {
                            paneTabs[paneIndex][tabIndex].tag = newTag
                        }
                    }
                    controller.state.workspaces[workspaceIndex].paneTabs = paneTabs
                }
            }
            for pane in controller.panes {
                if removeOld { pane.renameTagReferences(oldTag, to: newTag) }
                else { pane.refresh() }
            }
            controller.saveSession(); controller.rebuildSidebar()
        }
    }
    func removeTagFromSidebar(_ tag: String) {
        var custom = state.customTags ?? []; custom.removeAll { $0 == tag }; state.customTags = custom
        var removed = state.removedTags ?? []; if !removed.contains(tag) { removed.append(tag) }; state.removedTags = removed
        discoveredTags.remove(tag)
        TagColorHelper.syncTagChangeToFinder(remove: tag)
        saveSession(); rebuildSidebar()
        if active?.selectedTag == tag, let current = active?.currentURL { active?.navigate(current) }
    }
    @objc func addFavorite(_ sender: Any?) {
        guard let path = active?.requireContextDirectory()?.path else { return }
        if !state.favorites.contains(path) { state.favorites.append(path) }
        saveSession(); rebuildSidebar()
        footer.stringValue = "✓ 已将「\(URL(fileURLWithPath: path).lastPathComponent)」添加到侧边栏收藏"
    }
    func openURL(_ url: URL) {
        if let active {
            _ = active.enterDirectoryPath(url.path)
        }
    }
    @objc func revealInFinder(_ sender: Any?) {
        guard let pane = active else { return }
        if !pane.selectedURLs.isEmpty { pane.handleRevealOrOpenInFinder(targets: pane.selectedURLs) }
        else if let directory = pane.requireContextDirectory() { pane.handleRevealOrOpenInFinder(targets: [directory]) }
    }
    @objc func toggleDefaultFolderApp(_ sender: Any?) {
        if DefaultFolderAppManager.isPaneFlowDefaultForFolders {
            DefaultFolderAppManager.restoreFinderAsDefaultForFolders { [weak self] success in
                self?.footer.stringValue = success ? "✓ 已恢复使用「访达 (Finder)」作为默认文件夹打开应用" : "恢复失败：系统未将访达设为默认文件夹打开应用"
            }
        } else {
            DefaultFolderAppManager.setPaneFlowAsDefaultForFolders { [weak self] success in
                self?.footer.stringValue = success ? "✓ 已设置默认用 PaneFlow 打开文件夹" : "设置失败：系统未将 PaneFlow 设为默认文件夹打开应用"
            }
        }
    }
    func prompt(_ title: String, value: String = "", message: String = "") -> String? {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = message; alert.addButton(withTitle: "确定"); alert.addButton(withTitle: "取消")
        let field = NSTextField(string: value); field.frame = NSRect(x: 0, y: 0, width: 420, height: 26); alert.accessoryView = field; alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }
    func message(_ title: String, _ text: String) { let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal() }
    @discardableResult
    func recordUndo(_ inverse: [(URL, URL)], captured: FileUndoCapture? = nil) -> String? {
        let pairs = inverse.filter { $0.0.standardizedFileURL != $0.1.standardizedFileURL }
        guard !pairs.isEmpty else { return nil }
        guard pairs.count <= FileUndoCapture.maximumItems else {
            let warning = "本次超过 \(FileUndoCapture.maximumItems) 项，未记录撤销；已完成项目保留。"
            logs.append(warning); return warning
        }
        let effective: [FileUndoItem]
        if let captured {
            let recorded = pairs.compactMap { captured.recorded(current: $0.0, original: $0.1) }
            guard recorded.count == pairs.count else {
                let warning = "文件身份未完整记录，本次未记录撤销；文件操作结果保留。"
                logs.append(warning); return warning
            }
            effective = recorded
        } else { effective = pairs.map { FileUndoItem(current: $0.0, original: $0.1) } }
        guard effective.allSatisfy({ $0.identity != nil }) else {
            let warning = "无法可靠记录文件身份，本次未记录撤销；文件操作结果保留。"
            logs.append(warning); return warning
        }
        while !undoStack.isEmpty && undoStack.reduce(0, { $0 + $1.count }) + effective.count > FileUndoCapture.maximumItems {
            undoStack.removeFirst()
        }
        undoStack.append(effective)
        return nil
    }
    private func prepareUndoCaptureBudget() {
        // Never release an in-progress capture. Only evict complete, oldest undo operations.
        let windows = registeredWindowsIncludingSelf()
        while FileIdentity.availableCaptureSlots < FileUndoCapture.maximumItems {
            guard let oldest = windows.filter({ !$0.undoStack.isEmpty }).min(by: {
                ($0.undoStack.first?.first?.recordedAt ?? .distantFuture) < ($1.undoStack.first?.first?.recordedAt ?? .distantFuture)
            }) else { break }
            oldest.undoStack.removeFirst()
            oldest.logs.append("已释放较旧的撤销记录，为新文件操作保留身份记录资源。")
        }
    }
    func nextUndoOperation() -> [FileUndoItem]? {
        while let inverse = undoStack.popLast() {
            let effective = inverse.filter { !$0.isNoOp }
            if !effective.isEmpty { return effective }
        }
        return nil
    }
    @discardableResult
    func runTask(_ title: String, capturedUndo: FileUndoCapture? = nil, operation: @escaping () async throws -> [(URL, URL)], completion: ((Result<[(URL, URL)], Error>) -> Void)? = nil) -> Bool {
        guard !isWorking else {
            let error = NSError(domain: "PaneFlow.FileTask", code: 1, userInfo: [NSLocalizedDescriptionKey: "请等待当前文件任务完成。任务串行执行，避免操作相互覆盖。"])
            if let taskErrorHandler { taskErrorHandler("任务进行中", error) } else { message("任务进行中", error.localizedDescription) }
            return false
        }
        lastTaskError = nil; isWorking = true; footer.stringValue = "⏳ \(title)…"
        Task { @MainActor in
            do {
                let inverse = try await operation(); let warning = recordUndo(inverse, captured: capturedUndo)
                logs.append("✓ \(title)"); footer.stringValue = "✓ \(title)" + (warning.map { "；" + $0 } ?? "")
                completion?(.success(inverse))
            } catch {
                lastTaskError = error
                if let undoFailure = error as? FileUndoFailure {
                    if !undoFailure.pending.isEmpty { undoStack.append(undoFailure.pending) }
                    // The stack owns identity pins; retaining the same error must not keep pins
                    // alive after that history is evicted or its window closes.
                    lastTaskError = NSError(domain: "PaneFlow.Undo", code: 1,
                                            userInfo: [NSLocalizedDescriptionKey: undoFailure.localizedDescription])
                } else if let partial = error as? PartialFileTaskError { recordUndo(partial.inverse, captured: capturedUndo) }
                logs.append("✗ \(title)：\(error.localizedDescription)"); footer.stringValue = "任务失败；已完成项目可能已生效，请查看记录"
                completion?(.failure(error))
                if let taskErrorHandler { taskErrorHandler(title + "未全部完成", error) } else { message(title + "未全部完成", error.localizedDescription) }
            }
            isWorking = false; panes.forEach { $0.refresh() }
        }
        return true
    }
    @discardableResult
    func mutate(_ title: String, _ operation: @escaping () throws -> [(URL, URL)], completion: ((Result<[(URL, URL)], Error>) -> Void)? = nil) -> Bool {
        if !isWorking { prepareUndoCaptureBudget() }
        let capture = FileUndoCapture()
        return runTask(title, capturedUndo: capture, operation: {
            try await Task.detached(priority: .userInitiated) {
                try FileUndoRecording.$capture.withValue(capture) { try operation() }
            }.value
        }, completion: completion)
    }
    @discardableResult
    func transfer(_ urls: [URL], to directory: URL, move: Bool, completion: ((Result<[(URL, URL)], Error>) -> Void)? = nil) -> Bool {
        guard !urls.isEmpty else { return false }
        return mutate(move ? "移动 \(urls.count) 项" : "拷贝 \(urls.count) 项", {
            var inverse: [(URL, URL)] = []; var completed: [String] = []
            do {
                for source in urls {
                    if DropPolicy.isSameFolder(source, directory) {
                        // Like Finder: moving into the same folder is a no-op, copying creates a “副本”.
                        // The (source, source) pair lets cut/paste consume the clipboard; recordUndo drops it.
                        if move { inverse.append((source, source)) } else { _ = try FileOperations.duplicate(source) }
                        completed.append(source.lastPathComponent); continue
                    }
                    let result = try move ? FileOperations.move(source, to: directory) : FileOperations.copy(source, to: directory)
                    if move { inverse.append((result, source)) }
                    completed.append(source.lastPathComponent)
                }
            } catch { throw PartialFileTaskError(underlying: error, completed: completed, inverse: inverse) }
            return inverse
        }, completion: completion)
    }
    func perform(_ action: String, pane: BrowserPane) {
        switch action {
        case "copy": copy(nil)
        case "cut": cut(nil)
        case "paste": paste(nil)
        case "movePaste": movePaste(nil)
        case "pasteIntoSelectedFolder":
            if let folder = pane.selectedURLs.first { pasteItems(to: folder, forceMove: false) }
        case "movePasteIntoSelectedFolder":
            if let folder = pane.selectedURLs.first { pasteItems(to: folder, forceMove: true) }
        case "rename": renameFiles(nil)
        case "trash": trashFiles(nil)
        case "duplicate": duplicateFiles(nil)
        case "newFolder": newFolder(nil)
        case "newFile": newFile(nil)
        case "info": showInfo(nil)
        case "zip": zipFiles(nil)
        case "hash": hashFiles(nil)
        case "stash": stashFiles(nil)
        case "terminal": openTerminal(nil)
        case "tags": editTags(nil)
        case "reveal":
            if !pane.selectedURLs.isEmpty { pane.handleRevealOrOpenInFinder(targets: pane.selectedURLs) }
            else if let directory = pane.requireContextDirectory() { pane.handleRevealOrOpenInFinder(targets: [directory]) }
        case "openWith": openWith()
        case "share": share()
        case "copyPath": copyCurrentPath(nil)
        case "editor": openEditor(nil)
        case "editorChoose": openEditorChoose(nil)
        case "newTabSelection":
            if let url = pane.selectedURLs.first, (try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])).map({ $0.isDirectory == true && $0.isPackage != true }) == true {
                pane.newTab(url)
            }
        default: break
        }
    }
    @objc func copy(_ sender: Any?) {
        guard let urls = active?.selectedURLs, !urls.isEmpty else { return }
        footer.stringValue = clipboard.write(urls, cut: false) ? "已拷贝 \(urls.count) 项" : "未能写入剪贴板，请重试"
    }
    @objc func cut(_ sender: Any?) {
        guard let urls = active?.selectedURLs, !urls.isEmpty else { return }
        footer.stringValue = clipboard.write(urls, cut: true) ? "剪切 \(urls.count) 项，粘贴时移动" : "未能写入剪贴板，请重试"
    }
    @objc func paste(_ sender: Any?) { pasteItems(forceMove: false) }
    @objc func movePaste(_ sender: Any?) { pasteItems(forceMove: true) }
    func pasteItems(forceMove: Bool) {
        guard let pane = active else { return }
        guard pane.selectedTag == nil else {
            footer.stringValue = "当前为标签筛选结果视图，请先打开目标文件夹后再粘贴"
            return
        }
        pasteItems(to: pane.currentURL, forceMove: forceMove)
    }
    func pasteItems(to directory: URL, forceMove: Bool) {
        let snapshot = clipboard.snapshot(forceMove: forceMove)
        guard !snapshot.urls.isEmpty else { return }
        if snapshot.move && clipboard.isMoving(snapshot) { footer.stringValue = "剪贴板文件正在移动，请等待完成后再粘贴"; return }
        let accepted = transfer(snapshot.urls, to: directory, move: snapshot.move) { [clipboard] result in
            guard snapshot.move else { return }
            let moved: [URL]
            switch result {
            case .success(let inverse): moved = inverse.map { $0.1 }
            case .failure(let error): moved = (error as? PartialFileTaskError)?.inverse.map { $0.1 } ?? []
            }
            clipboard.finishMove(snapshot, movedURLs: moved)
        }
        if accepted && snapshot.move { clipboard.beginMove(snapshot) }
    }
    @objc override func selectAll(_ sender: Any?) { active?.selectAllFiles() }
    @objc func newFolder(_ sender: Any?) {
        guard let pane = active, pane.requireContextDirectory() != nil,
              let name = prompt("新建文件夹", value: "新建文件夹") else { return }
        createItem(named: name, directory: true, in: pane)
    }
    @objc func newFile(_ sender: Any?) {
        guard let pane = active, pane.requireContextDirectory() != nil,
              let name = prompt("新建文件", value: "新建文本.txt") else { return }
        createItem(named: name, directory: false, in: pane)
    }
    func createItem(named name: String, directory isDirectory: Bool, in pane: BrowserPane) {
        guard let target = pane.requireContextDirectory() else { return }
        var created: URL?
        mutate(isDirectory ? "新建文件夹" : "新建文件", {
            created = try isDirectory ? FileOperations.createFolder(in: target, name: name) : FileOperations.createFile(in: target, name: name)
            return []
        }, completion: { [weak self, weak pane] result in
            guard case .success = result, let created else { return }
            if pane?.selectedTag == nil { pane?.pendingSelectURL = created.standardizedFileURL }
            self?.footer.stringValue = "✓ 已创建：\(created.path)" + (pane?.selectedTag != nil ? "（当前标签列表仅显示已标记项目）" : "")
        })
    }
    @objc func renameFiles(_ sender: Any?) {
        guard let urls = active?.selectedURLs, !urls.isEmpty else { return }
        if urls.count == 1, let source = urls.first { guard let name = prompt("重命名", value: source.lastPathComponent) else { return }; mutate("重命名") { let target = try FileOperations.rename(source, to: name); return target.standardizedFileURL == source.standardizedFileURL ? [] : [(target, source)] }; return }
        guard let find = prompt("批量重命名 · 查找", message: "按文字替换，扩展名也包含在内。下一步会预览全部结果。"), !find.isEmpty, let replace = prompt("批量重命名 · 替换为") else { return }
        do { let plan = try FileOperations.batchRenamePlan(urls, find: find, replace: replace); let a = NSAlert(); a.messageText = "确认重命名 \(plan.count) 项"; a.informativeText = plan.prefix(30).map { "\($0.source.lastPathComponent) → \($0.destination.lastPathComponent)" }.joined(separator: "\n") + (plan.count > 30 ? "\n…仅显示前 30 项" : ""); a.addButton(withTitle: "执行"); a.addButton(withTitle: "取消"); if a.runModal() == .alertFirstButtonReturn { mutate("批量重命名") { try FileOperations.applyRename(plan); return plan.filter { $0.source.standardizedFileURL != $0.destination.standardizedFileURL }.map { ($0.destination, $0.source) } } } }
        catch { message("无法重命名", error.localizedDescription) }
    }
    @objc func duplicateFiles(_ sender: Any?) {
        guard let pane = active else { return }
        let urls = pane.selectedURLs
        guard !urls.isEmpty else { return }
        mutate("制作副本") {
            var lastCreated: URL?
            for u in urls { lastCreated = try FileOperations.duplicate(u) }
            if let lastCreated {
                Task { @MainActor in pane.pendingSelectURL = lastCreated.standardizedFileURL }
            }
            return []
        }
    }
    @objc func trashFiles(_ sender: Any?) { let urls = active?.selectedURLs ?? []; guard !urls.isEmpty else { return }; let a = NSAlert(); a.messageText = "将 \(urls.count) 项移到废纸篓？"; a.informativeText = "可通过撤销文件操作尝试放回原处。"; a.addButton(withTitle: "移到废纸篓"); a.addButton(withTitle: "取消"); guard a.runModal() == .alertFirstButtonReturn else { return }; mutate("移到废纸篓") { var inverse: [(URL, URL)] = []; var completed: [String] = []; do { for u in urls { inverse.append((try FileOperations.trash(u), u)); completed.append(u.lastPathComponent) } } catch { throw PartialFileTaskError(underlying: error, completed: completed, inverse: inverse) }; return inverse } }
    @objc func undoFile(_ sender: Any?) {
        guard !isWorking, let inverse = nextUndoOperation() else { return }
        mutate("撤销") {
            var pending = inverse; var completed: [String] = []
            do {
                while let item = pending.last {
                    try item.restore()
                    completed.append(item.original.lastPathComponent); pending.removeLast()
                }
            } catch { throw FileUndoFailure(underlying: error, pending: pending, completed: completed) }
            return []
        }
    }
    @objc func editTags(_ sender: Any?) {
        let urls = active?.selectedURLs ?? []
        guard !urls.isEmpty, let tags = prompt("编辑标签", value: urls.count == 1 ? ((try? urls[0].resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []).joined(separator: ", ") : "", message: "以逗号分隔；将替换所选文件的标签，空白会清除标签。") else { return }
        let values = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        mutate("编辑标签") { for u in urls { try FileOperations.setTags(values, for: u) }; return [] }
    }
    @objc func showInfo(_ sender: Any?) {
        guard let pane = active, let u = pane.selectedURLs.first ?? pane.requireContextDirectory() else { return }
        Task { @MainActor in
            do {
                let infoText = try await Task.detached { () -> (String, String) in
                    let e = try FileEntry.read(u)
                    let attrs = (try? FileManager.default.attributesOfItem(atPath: u.path)) ?? [:]
                    let created = (attrs[.creationDate] as? Date)?.description ?? "未知"
                    let posix = (attrs[.posixPermissions] as? NSNumber).map { String(format: "%03o", $0.intValue) } ?? "—"
                    let childSummary: String
                    if e.isDirectory && !e.isPackage {
                        let count = (try? FileManager.default.contentsOfDirectory(atPath: u.path).count) ?? 0
                        childSummary = "包含项目：\(count) 项"
                    } else {
                        childSummary = "大小：\(ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file))（\(e.size) 字节）"
                    }
                    let details = [
                        "路径：\(e.url.path)",
                        "种类：\(e.isDirectory ? (e.isPackage ? "应用程序 / 程序包" : "文件夹") : (e.url.pathExtension.isEmpty ? "文件" : "\(e.url.pathExtension.uppercased()) 文件"))",
                        childSummary,
                        "创建时间：\(created)",
                        "修改时间：\(e.modified?.description ?? "未知")",
                        "权限 (POSIX)：\(posix)",
                        "标签：\(e.tags.isEmpty ? "无" : e.tags.joined(separator: "、"))"
                    ].joined(separator: "\n")
                    return (e.name, details)
                }.value
                let alert = NSAlert()
                alert.messageText = infoText.0
                alert.informativeText = infoText.1
                alert.icon = AppIconCache.shared.iconImmediate(for: u)
                alert.addButton(withTitle: "确定")
                alert.addButton(withTitle: "拷贝路径")
                alert.addButton(withTitle: "编辑标签…")
                alert.addButton(withTitle: "在访达中显示")
                let resp = alert.runModal()
                if resp == .alertSecondButtonReturn {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(u.path, forType: .string)
                    self.footer.stringValue = "✓ 已拷贝路径：\(u.path)"
                } else if resp == .alertThirdButtonReturn {
                    self.editTags(nil)
                } else if resp.rawValue == NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1 {
                    NSWorkspace.shared.activateFileViewerSelecting([u])
                }
            } catch { message("无法读取简介", error.localizedDescription) }
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let currentLayout = state.workspaces.indices.contains(state.selected) ? state.workspaces[state.selected].layout : 0
        switch menuItem.action {
        case #selector(toggleHidden(_:)):
            menuItem.state = (active?.hidden == true) ? .on : .off
            return active != nil
        case #selector(viewModeList(_:)):
            menuItem.state = (active?.viewMode == 0) ? .on : .off
            return active != nil
        case #selector(viewModeIcons(_:)):
            menuItem.state = (active?.viewMode == 1) ? .on : .off
            return active != nil
        case #selector(viewModeColumns(_:)):
            menuItem.state = (active?.viewMode == 2) ? .on : .off
            return active != nil
        case #selector(viewModeGallery(_:)):
            menuItem.state = (active?.viewMode == 3) ? .on : .off
            return active != nil
        case #selector(layoutOne(_:)):
            menuItem.state = (currentLayout == 0) ? .on : .off
            return true
        case #selector(layoutTwo(_:)):
            menuItem.state = (currentLayout == 1) ? .on : .off
            return true
        case #selector(layoutFour(_:)):
            menuItem.state = (currentLayout == 5) ? .on : .off
            return true
        case #selector(setCurrentLayoutAsDefaultForNewWorkspace(_:)):
            menuItem.state = (currentLayout == defaultWorkspaceLayout) ? .on : .off
            menuItem.title = "将当前布局（\(Self.layoutNames[min(max(currentLayout, 0), Self.layoutNames.count - 1)])）设为新建工作区默认"
            return true
        case #selector(toggleDefaultFolderApp(_:)):
            menuItem.state = DefaultFolderAppManager.isPaneFlowDefaultForFolders ? .on : .off
            return true
        case #selector(undoFile(_:)):
            return !isWorking && !undoStack.isEmpty
        case #selector(paste(_:)), #selector(movePaste(_:)):
            return active?.selectedTag == nil && clipboard.pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        case #selector(goBack(_:)):
            return !(active?.history.isEmpty ?? true)
        case #selector(goForward(_:)):
            return !(active?.forward.isEmpty ?? true)
        case #selector(openSelectedItems(_:)), #selector(copy(_:)), #selector(cut(_:)), #selector(renameFiles(_:)), #selector(duplicateFiles(_:)), #selector(trashFiles(_:)), #selector(zipFiles(_:)), #selector(hashFiles(_:)), #selector(editTags(_:)):
            return !(active?.selectedURLs.isEmpty ?? true)
        default:
            return true
        }
    }
    @objc func zipFiles(_ sender: Any?) { guard let p = active, !p.selectedURLs.isEmpty, let directory = p.requireContextDirectory(), let name = prompt("压缩为 ZIP", value: "归档.zip") else { return }; let urls = p.selectedURLs; do { try FileOperations.validateName(name) } catch { message("无效名称", error.localizedDescription); return }; let target = directory.appendingPathComponent(name); runTask("创建 ZIP", operation: { try await FileOperations.createZIP(urls, at: target); return [] }, completion: { [weak self] result in if case .success = result { self?.footer.stringValue = "✓ 已创建 ZIP：\(target.path)" } }) }
    @objc func hashFiles(_ sender: Any?) { guard let u = active?.selectedURLs.first else { return }; runTask("计算 SHA-256") { let hash = try await FileOperations.sha256(u); await MainActor.run { self.message(u.lastPathComponent, hash) }; return [] } }
    @objc func stashFiles(_ sender: Any?) { for u in active?.selectedURLs ?? [] { if !state.stash.contains(u.path) { state.stash.append(u.path) } }; saveSession(); rebuildSidebar(); footer.stringValue = "暂存架现有 \(state.stash.count) 项（仅保存引用）" }
    @objc func showStash(_ sender: Any?) { let a = NSAlert(); a.messageText = "暂存架 · \(state.stash.count) 项"; a.informativeText = state.stash.prefix(30).joined(separator: "\n"); for t in ["拷贝到当前目录", "移到当前目录", "清空引用", "取消"] { a.addButton(withTitle: t) }; let r = a.runModal(); if r == .alertFirstButtonReturn, let d = active?.requireContextDirectory() { transfer(state.stash.map { URL(fileURLWithPath: $0) }, to: d, move: false) } else if r == .alertSecondButtonReturn, let d = active?.requireContextDirectory() { transfer(state.stash.map { URL(fileURLWithPath: $0) }, to: d, move: true) } else if r == .alertThirdButtonReturn { state.stash = []; saveSession(); rebuildSidebar() } }
    @objc func showTasks(_ sender: Any?) { message("任务记录", logs.suffix(30).joined(separator: "\n") + (isWorking ? "\n当前任务执行中" : "")) }
    @objc func refreshFiles(_ sender: Any?) { active?.refresh() }
    @objc func toggleHidden(_ sender: Any?) { active?.toggleHidden() }
    @objc func previewFiles(_ sender: Any?) { active?.quickLook() }
    @objc func goToFolder(_ sender: Any?) { active?.focusPath() }
    @objc func goUp(_ sender: Any?) { active?.goUp() }
    @objc func goBack(_ sender: Any?) { active?.goBack() }
    @objc func goForward(_ sender: Any?) { active?.goForward() }

    // MARK: - Terminal & Editor Integration

    func currentTargetDirectoryForTerminal() -> URL? {
        active?.targetDirectoryForTerminal
    }

    func currentTargetURLsForEditor() -> [URL] {
        active?.targetURLsForEditor ?? []
    }

    @objc func openTerminal(_ sender: Any?) {
        guard let directory = currentTargetDirectoryForTerminal() else { return }
        openTerminal(at: directory)
    }

    func openTerminal(at directory: URL, using app: ExternalAppInfo? = nil) {
        let chosen = app ?? ExternalAppDetector.preferredTerminal
        guard let terminalApp = chosen else {
            message("无法打开终端", "未在系统中检测到可用的终端应用。")
            return
        }
        NSWorkspace.shared.open([directory], withApplicationAt: terminalApp.url, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            DispatchQueue.main.async {
                if let error {
                    self?.message("无法在此处打开终端", error.localizedDescription)
                } else {
                    self?.footer.stringValue = "✓ 已在 \(terminalApp.name) 中打开：\(directory.path)"
                }
            }
        }
    }

    @objc func openEditor(_ sender: Any?) {
        let targets = currentTargetURLsForEditor()
        guard !targets.isEmpty else { return }
        openEditor(targets: targets)
    }

    func openEditor(targets: [URL], using app: ExternalAppInfo? = nil) {
        if let editorApp = app ?? ExternalAppDetector.preferredEditor {
            NSWorkspace.shared.open(targets, withApplicationAt: editorApp.url, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
                DispatchQueue.main.async {
                    if let error {
                        self?.message("无法用编辑器打开", error.localizedDescription)
                    } else {
                        self?.footer.stringValue = "✓ 已用 \(editorApp.name) 打开 \(targets[0].lastPathComponent)"
                    }
                }
            }
        } else {
            openEditorChoose(nil)
        }
    }

    @objc func openEditorChoose(_ sender: Any?) {
        let targets = currentTargetURLsForEditor()
        guard !targets.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.message = "选择用于打开文件夹/文件的编辑器（如 Cursor、Antigravity、VS Code、Xcode 等），选择后将记为默认编辑器"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        guard panel.runModal() == .OK, let editorURL = panel.url else { return }
        let info = ExternalAppInfo(name: editorURL.deletingPathExtension().lastPathComponent, url: editorURL, bundleIdentifier: Bundle(url: editorURL)?.bundleIdentifier)
        ExternalAppDetector.preferredEditor = info
        updateToolbarState()
        openEditor(targets: targets, using: info)
    }

    func buildTerminalMenu(for directory: URL?) -> NSMenu {
        let menu = NSMenu()
        let terminals = ExternalAppDetector.installedTerminals()
        let preferred = ExternalAppDetector.preferredTerminal
        for app in terminals {
            let isDefault = app.url.standardizedFileURL == preferred?.url.standardizedFileURL
            let item = NSMenuItem(title: isDefault ? "用 \(app.name) 打开（默认）" : "用 \(app.name) 打开", action: #selector(selectTerminalFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = (app, directory)
            item.state = isDefault ? .on : .off
            let icon = NSWorkspace.shared.icon(forFile: app.url.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            menu.addItem(item)
        }
        return menu
    }

    @objc private func selectTerminalFromMenu(_ sender: NSMenuItem) {
        guard let (app, customDir) = sender.representedObject as? (ExternalAppInfo, URL?) else { return }
        ExternalAppDetector.preferredTerminal = app
        updateToolbarState()
        if let dir = customDir ?? currentTargetDirectoryForTerminal() {
            openTerminal(at: dir, using: app)
        }
    }

    func buildEditorMenu(for targets: [URL]?) -> NSMenu {
        let menu = NSMenu()
        let editors = ExternalAppDetector.installedEditors()
        let preferred = ExternalAppDetector.preferredEditor
        for app in editors {
            let isDefault = app.url.standardizedFileURL == preferred?.url.standardizedFileURL
            let item = NSMenuItem(title: isDefault ? "用 \(app.name) 打开（默认）" : "用 \(app.name) 打开", action: #selector(selectEditorFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = (app, targets)
            item.state = isDefault ? .on : .off
            let icon = NSWorkspace.shared.icon(forFile: app.url.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            menu.addItem(item)
        }
        if !editors.isEmpty { menu.addItem(.separator()) }
        let choose = NSMenuItem(title: "选择其他应用程序…", action: #selector(openEditorChoose(_:)), keyEquivalent: "")
        choose.target = self
        choose.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil)
        menu.addItem(choose)
        return menu
    }

    @objc private func selectEditorFromMenu(_ sender: NSMenuItem) {
        guard let (app, customTargets) = sender.representedObject as? (ExternalAppInfo, [URL]?) else { return }
        ExternalAppDetector.preferredEditor = app
        updateToolbarState()
        let resolvedTargets = customTargets ?? currentTargetURLsForEditor()
        if !resolvedTargets.isEmpty {
            openEditor(targets: resolvedTargets, using: app)
        }
    }

    @objc func connectServer(_ sender: Any?) { guard let text = prompt("连接系统共享", value: "smb://", message: "由 macOS 处理 SMB / AFP / NFS 挂载；挂载后从「卷与共享」浏览。FTP/SFTP 和云盘原生连接尚未实现。"), let url = URL(string: text), ["smb", "afp", "nfs"].contains(url.scheme?.lowercased() ?? "") else { return }; NSWorkspace.shared.open(url) }
    func openWith() { let urls = active?.selectedURLs ?? []; guard !urls.isEmpty else { return }; let panel = NSOpenPanel(); panel.message = "选择用于打开所选文件的应用程序"; panel.directoryURL = URL(fileURLWithPath: "/Applications"); panel.allowedContentTypes = [.application]; if panel.runModal() == .OK, let app = panel.url { NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) } }
    func share() { guard let p = active, !p.selectedURLs.isEmpty else { return }; NSSharingServicePicker(items: p.selectedURLs).show(relativeTo: p.view.bounds, of: p.view, preferredEdge: .minY) }
    @objc func showAbout(_ sender: Any?) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        message("PaneFlow \(version)（\(build)）", "原生多窗格文件管理器 · 研究实现版\n列表 / 图标 / 分栏 / 画廊\n12 种布局 / 多工作区 / 单栏多标签页 / 彩色标签 / 快捷终端与编辑器 / 路径直达\nTab 或 ⌃1~4 切换面板；⌘⇧G 输入路径；⌘⌥2 双栏；⌘⇧. 隐藏文件。")
    }
    func stopSearch() { searchQuery?.stop(); searchQuery = nil; if let token = searchToken { NotificationCenter.default.removeObserver(token) }; searchToken = nil }
    @objc func spotlightSearch(_ sender: Any?) {
        guard let directory = active?.requireContextDirectory(), let text = prompt("聚焦搜索", message: "在当前目录及其子目录按文件名查询系统索引。索引禁用或尚未完成时可能没有结果。"), !text.isEmpty else { return }
        stopSearch(); let query = NSMetadataQuery(); query.searchScopes = [directory.path]; query.predicate = NSPredicate(format: "%K CONTAINS[cd] %@", NSMetadataItemFSNameKey, text)
        searchQuery = query
        searchToken = NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main) { [weak self] _ in
            guard let self = self else { return }; query.disableUpdates(); let urls = query.results.compactMap { ($0 as? NSMetadataItem)?.value(forAttribute: NSMetadataItemPathKey) as? String }.map { URL(fileURLWithPath: $0) }; query.stop(); self.presentSearch(urls, term: text)
        }
        footer.stringValue = "聚焦搜索中…"; query.start()
    }
    var searchResults: [URL] = []
    func presentSearch(_ urls: [URL], term: String) {
        searchPanel?.close()
        searchResults = urls; let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 720, height: 500), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false); panel.title = "搜索「\(term)」· \(urls.count) 项"
        panel.isReleasedWhenClosed = false
        let scroll = NSScrollView(); let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 5; stack.translatesAutoresizingMaskIntoConstraints = false; scroll.documentView = stack; scroll.hasVerticalScroller = true; panel.contentView = scroll; stack.widthAnchor.constraint(equalTo: scroll.widthAnchor).isActive = true
        for (i, url) in urls.prefix(500).enumerated() { let b = button(url.path, #selector(openSearchResult(_:))); b.tag = i; b.isBordered = false; stack.addArrangedSubview(b) }
        if urls.isEmpty { stack.addArrangedSubview(NSTextField(labelWithString: "没有索引结果。请检查 Spotlight 索引状态。")) }; if urls.count > 500 { stack.addArrangedSubview(NSTextField(labelWithString: "只展示前 500 项，请缩小搜索范围。")) }
        searchPanel = panel; panel.center(); panel.makeKeyAndOrderFront(nil); footer.stringValue = "搜索完成：\(urls.count) 项"
    }
    @objc func openSearchResult(_ sender: NSButton) {
        guard searchResults.indices.contains(sender.tag), let pane = active else { return }
        let target = searchResults[sender.tag].standardizedFileURL
        guard FileManager.default.fileExists(atPath: target.path) else {
            footer.stringValue = "搜索结果已不存在：\(target.lastPathComponent)"
            return
        }
        pane.pendingSelectURL = target
        pane.navigate(target.deletingLastPathComponent())
        searchPanel?.close()
    }
}

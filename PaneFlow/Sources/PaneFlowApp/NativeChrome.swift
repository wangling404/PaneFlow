import AppKit

struct SidebarItem {
    var title: String
    var symbol: String = ""
    var path: String? = nil
    var action: String? = nil
    var tagName: String? = nil
    var isFavorite = false
    var isGroup = false
}

private final class SidebarTableView: NSTableView {
    var onContextMenu: ((Int) -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0 else { return nil }
        return onContextMenu?(row)
    }
}

/// Uses system source-list selection, typography, color tag dots, context menus and drag-drop tagging.
final class SourceSidebar: NSVisualEffectView, NSTableViewDataSource, NSTableViewDelegate {
    private let table = SidebarTableView()
    private var items: [SidebarItem] = []
    private var updating = false
    private var selectionHandledInClick = false
    var diagnosticTable: NSTableView { table }
    func diagnosticRow(path: String) -> Int? { items.firstIndex { $0.path == path && !$0.isGroup } }
    var diagnosticSelectedTag: String? {
        guard items.indices.contains(table.selectedRow) else { return nil }
        return items[table.selectedRow].tagName
    }
    var onSelect: ((SidebarItem) -> Void)?
    var onOpenInNewTab: ((SidebarItem) -> Void)?
    var onRemoveFavorite: ((String) -> Void)?
    var onOpenTerminalAtPath: ((String) -> Void)?
    var onOpenEditorAtPath: ((String) -> Void)?
    var onAddTag: (() -> Void)?
    var onRenameTag: ((String) -> Void)?
    var onRemoveTag: ((String) -> Void)?
    var onDropToTag: (([URL], String) -> Void)?
    var onDropToFolder: (([URL], URL, Bool) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .sidebar; blendingMode = .behindWindow; state = .followsWindowActiveState
        table.style = .sourceList; table.backgroundColor = .clear
        table.headerView = nil
        table.floatsGroupRows = false
        table.focusRingType = .none; table.allowsEmptySelection = true
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.delegate = self; table.dataSource = self
        table.target = self; table.action = #selector(handleRowClick(_:))
        table.registerForDraggedTypes([.fileURL])
        table.onContextMenu = { [weak self] row in self?.buildContextMenu(for: row) }
        let column = NSTableColumn(identifier: .init("location")); table.addTableColumn(column)
        let scroll = NSScrollView(); scroll.drawsBackground = false
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.documentView = table; scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func reload(_ items: [SidebarItem], selectedPath: String?) {
        updating = true; self.items = items; table.reloadData()
        if let selectedPath, let row = items.firstIndex(where: { $0.path == selectedPath && !$0.isGroup }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else { table.deselectAll(nil) }
        updating = false
    }
    func selectTag(_ tag: String) {
        updating = true
        if let row = items.firstIndex(where: { $0.tagName == tag }) { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        updating = false
    }
    func select(path: String) {
        updating = true
        if let row = items.firstIndex(where: { $0.path == path && !$0.isGroup }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else { table.deselectAll(nil) }
        updating = false
    }
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { items[row].isGroup }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { !items[row].isGroup }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { items[row].isGroup ? 30 : 28 }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = items[row]
        let id = NSUserInterfaceItemIdentifier(item.isGroup ? "section" : "location")
        let cell: NSTableCellView
        if let reused = table.makeView(withIdentifier: id, owner: self) as? NSTableCellView { cell = reused }
        else {
            cell = NSTableCellView(); cell.identifier = id
            let label = NSTextField(labelWithString: ""); label.translatesAutoresizingMaskIntoConstraints = false
            label.lineBreakMode = .byTruncatingMiddle; cell.addSubview(label); cell.textField = label
            if item.isGroup {
                label.font = .systemFont(ofSize: 11, weight: .semibold); label.textColor = .secondaryLabelColor
                NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6), label.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -4)])
            } else {
                label.font = .systemFont(ofSize: 13)
                let image = NSImageView(); image.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(image); cell.imageView = image
                NSLayoutConstraint.activate([
                    image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6), image.centerYAnchor.constraint(equalTo: cell.centerYAnchor), image.widthAnchor.constraint(equalToConstant: 18), image.heightAnchor.constraint(equalToConstant: 18),
                    label.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 8), label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -5), label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            }
        }
        cell.textField?.stringValue = item.title
        if !item.isGroup {
            if let tag = item.tagName {
                cell.imageView?.contentTintColor = nil
                cell.imageView?.image = TagColorHelper.dotImage(for: tag, diameter: 11)
                cell.toolTip = "点击筛选「\(tag)」标签文件；可将文件拖拽到此处打标签，右键管理标签"
            } else {
                cell.imageView?.contentTintColor = .controlAccentColor
                cell.imageView?.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: item.title)
                cell.toolTip = item.path ?? item.title
            }
        }
        cell.setAccessibilityLabel(item.title)
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updating, items.indices.contains(table.selectedRow), !items[table.selectedRow].isGroup else { return }
        selectionHandledInClick = true
        onSelect?(items[table.selectedRow])
        DispatchQueue.main.async { [weak self] in self?.selectionHandledInClick = false }
    }

    @objc private func handleRowClick(_ sender: NSTableView) {
        let row = table.clickedRow
        guard !updating, !selectionHandledInClick,
              items.indices.contains(row), !items[row].isGroup else { return }
        if table.selectedRow != row {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            onSelect?(items[row])
        }
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard dropOperation == .on, items.indices.contains(row), !items[row].isGroup,
              info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else { return [] }
        let item = items[row]
        if item.tagName != nil { return .copy }
        if let path = item.path { return DropPolicy.operation(info, destination: URL(fileURLWithPath: path)) }
        return []
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        guard items.indices.contains(row) else { return false }
        let urls = DropPolicy.fileURLs(info)
        guard !urls.isEmpty else { return false }
        let item = items[row]
        if let tag = item.tagName {
            onDropToTag?(urls, tag)
            return true
        }
        if let path = item.path {
            let folder = URL(fileURLWithPath: path)
            let operation = DropPolicy.operation(info, destination: folder)
            guard !operation.isEmpty else { return false }
            onDropToFolder?(urls, folder, operation == .move)
            return true
        }
        return false
    }

    private func buildContextMenu(for row: Int) -> NSMenu? {
        guard items.indices.contains(row) else { return nil }
        let item = items[row]
        if item.isGroup {
            if item.title == "标签" {
                let menu = NSMenu()
                let add = NSMenuItem(title: "新建/查找标签…", action: #selector(contextAddTag), keyEquivalent: "")
                add.target = self; add.image = NSImage(systemSymbolName: "tag.fill", accessibilityDescription: nil)
                menu.addItem(add)
                return menu
            }
            return nil
        }
        if let tag = item.tagName {
            let menu = NSMenu()
            let viewItem = NSMenuItem(title: "在当前栏筛选「\(tag)」", action: #selector(contextSelectRow(_:)), keyEquivalent: "")
            viewItem.tag = row; viewItem.target = self
            viewItem.image = TagColorHelper.dotImage(for: tag, diameter: 10)
            menu.addItem(viewItem)

            let newTabItem = NSMenuItem(title: "在新标签页筛选「\(tag)」", action: #selector(contextOpenNewTabRow(_:)), keyEquivalent: "")
            newTabItem.tag = row; newTabItem.target = self
            newTabItem.image = NSImage(systemSymbolName: "plus.square.on.square", accessibilityDescription: nil)
            menu.addItem(newTabItem)

            menu.addItem(.separator())

            let add = NSMenuItem(title: "新建自定义标签…", action: #selector(contextAddTag), keyEquivalent: "")
            add.target = self; add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
            menu.addItem(add)

            let rename = NSMenuItem(title: "重命名标签「\(tag)」…", action: #selector(contextRenameTag(_:)), keyEquivalent: "")
            rename.representedObject = tag; rename.target = self
            rename.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
            menu.addItem(rename)

            let remove = NSMenuItem(title: "从侧边栏移除「\(tag)」", action: #selector(contextRemoveTag(_:)), keyEquivalent: "")
            remove.representedObject = tag; remove.target = self
            remove.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
            menu.addItem(remove)
            return menu
        }
        if let path = item.path {
            let menu = NSMenu()
            let openItem = NSMenuItem(title: "在当前栏打开", action: #selector(contextSelectRow(_:)), keyEquivalent: "")
            openItem.tag = row; openItem.target = self
            openItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            menu.addItem(openItem)

            let openTab = NSMenuItem(title: "在当前栏新建标签页打开", action: #selector(contextOpenNewTabRow(_:)), keyEquivalent: "")
            openTab.tag = row; openTab.target = self
            openTab.image = NSImage(systemSymbolName: "plus.square.on.square", accessibilityDescription: nil)
            menu.addItem(openTab)

            menu.addItem(.separator())

            let term = NSMenuItem(title: "在此处打开终端", action: #selector(contextTerminalPath(_:)), keyEquivalent: "")
            term.representedObject = path; term.target = self
            term.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
            menu.addItem(term)

            let editor = NSMenuItem(title: "用编辑器打开", action: #selector(contextEditorPath(_:)), keyEquivalent: "")
            editor.representedObject = path; editor.target = self
            editor.image = NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: nil)
            menu.addItem(editor)

            if item.isFavorite {
                menu.addItem(.separator())
                let remove = NSMenuItem(title: "从收藏中移除", action: #selector(contextRemoveFavorite(_:)), keyEquivalent: "")
                remove.representedObject = path; remove.target = self
                remove.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
                menu.addItem(remove)
            }
            return menu
        }
        return nil
    }

    @objc private func contextSelectRow(_ sender: NSMenuItem) {
        guard items.indices.contains(sender.tag) else { return }
        onSelect?(items[sender.tag])
    }
    @objc private func contextOpenNewTabRow(_ sender: NSMenuItem) {
        guard items.indices.contains(sender.tag) else { return }
        onOpenInNewTab?(items[sender.tag])
    }
    @objc private func contextAddTag() { onAddTag?() }
    @objc private func contextRenameTag(_ sender: NSMenuItem) {
        if let tag = sender.representedObject as? String { onRenameTag?(tag) }
    }
    @objc private func contextRemoveTag(_ sender: NSMenuItem) {
        if let tag = sender.representedObject as? String { onRemoveTag?(tag) }
    }
    @objc private func contextTerminalPath(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { onOpenTerminalAtPath?(path) }
    }
    @objc private func contextEditorPath(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { onOpenEditorAtPath?(path) }
    }
    @objc private func contextRemoveFavorite(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { onRemoveFavorite?(path) }
    }
}

final class BorderlessSplitView: NSSplitView {
    var customDividerThickness: CGFloat = 1.0
    override var dividerThickness: CGFloat { customDividerThickness }
    override var dividerColor: NSColor { .clear }
    override func drawDivider(in rect: NSRect) {
        // Transparent divider so pane cards and containers show clean rounded corners without rectangular grid lines
    }
}

final class RoundedGridContainerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        applyAppearance()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        applyAppearance()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }
    private func applyAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.035)
                : NSColor.black.withAlphaComponent(0.028)).cgColor
            layer?.borderWidth = 1.0
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.14 : 0.10).cgColor
        }
    }
}

final class ContentSurface: NSView {
    var onWidthChange: ((CGFloat) -> Void)?
    var onAppearanceChange: (() -> Void)?
    private var previousWidth: CGFloat = -1
    override var isOpaque: Bool { false }
    override func layout() {
        super.layout()
        if abs(bounds.width - previousWidth) > 0.5 { previousWidth = bounds.width; onWidthChange?(bounds.width) }
    }
    override func draw(_ dirtyRect: NSRect) {
        // Transparent backdrop so the area outside cardView's rounded corners never forms a right-angled rectangle
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        onAppearanceChange?()
    }
}

extension FileWindow: NSToolbarDelegate {
    static let layoutSymbols = [
        "rectangle",
        "rectangle.split.2x1",
        "rectangle.split.1x2",
        "rectangle.split.3x1",
        "rectangle.split.1x3",
        "rectangle.split.2x2",
        "sidebar.left",
        "sidebar.right",
        "rectangle.split.3x1.fill",
        "rectangle.split.1x2.fill",
        "rectangle.leftthird.inset.filled",
        "rectangle.rightthird.inset.filled"
    ]

    func configureToolbar() {
        guard let window else { return }
        window.title = "PaneFlow"; window.titleVisibility = .visible
        window.titlebarAppearsTransparent = true; window.toolbarStyle = .unified
        let toolbar = NSToolbar(identifier: "PaneFlow.main-toolbar")
        toolbar.delegate = self; toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true; toolbar.autosavesConfiguration = SmokeCheck.output == nil
        window.toolbar = toolbar
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        ["sidebar", "view-mode", "pane-layout", "new-folder", "quick-look", "share", "stash", "tasks", "terminal", "editor", "search"].map { .init($0) } + [.flexibleSpace, .space]
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("sidebar"), .flexibleSpace, .init("view-mode"), .init("pane-layout"), .space, .init("new-folder"), .init("quick-look"), .init("share"), .init("stash"), .init("terminal"), .init("editor"), .init("search")]
    }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id.rawValue == "search" {
            let item = NSSearchToolbarItem(itemIdentifier: id)
            item.preferredWidthForSearchField = 220
            item.searchField.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
            item.searchField.placeholderString = "筛选当前文件夹"; item.searchField.target = self
            item.searchField.action = #selector(filterActivePane(_:)); item.searchField.sendsSearchStringImmediately = true
            item.label = "搜索"; item.toolTip = "筛选当前文件夹；按 ⌘⇧F 搜索子文件夹"
            toolbarSearch = item.searchField
            return item
        }
        if id.rawValue == "view-mode" {
            let item = NSToolbarItem(itemIdentifier: id)
            let symbols = ["list.bullet", "square.grid.2x2", "rectangle.split.3x1", "rectangle.bottomthird.inset.filled"]
            let control = NSSegmentedControl(images: symbols.map { NSImage(systemSymbolName: $0, accessibilityDescription: nil)! }, trackingMode: .selectOne, target: self, action: #selector(changeViewMode(_:)))
            control.segmentStyle = .separated; control.selectedSegment = active?.viewMode ?? 0
            for (index, title) in ["列表", "图标", "分栏", "画廊"].enumerated() { control.setToolTip(title, forSegment: index); control.setWidth(29, forSegment: index) }
            control.setAccessibilityLabel("浏览视图")
            item.view = control; item.label = "显示"; item.paletteLabel = "浏览视图"; viewModeControl = control
            return item
        }
        if id.rawValue == "pane-layout" {
            let item = NSMenuToolbarItem(itemIdentifier: id)
            let currentLayout = min(max(state.workspaces[state.selected].layout, 0), Self.layoutNames.count - 1)
            item.image = NSImage(systemSymbolName: Self.layoutSymbols[currentLayout], accessibilityDescription: "窗格布局")
            item.label = "布局"; item.toolTip = "切换窗格布局（当前：\(Self.layoutNames[currentLayout])）"
            item.menu = buildLayoutMenu()
            layoutToolbar = item
            return item
        }
        if id.rawValue == "terminal" {
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: "在此打开终端")
            item.label = "终端"
            item.paletteLabel = "在此打开终端"
            item.toolTip = "在当前路径打开终端（长按或点箭头可切换终端应用）"
            item.target = self
            item.action = #selector(openTerminal(_:))
            item.showsIndicator = true
            item.menu = buildTerminalMenu(for: nil)
            terminalToolbar = item
            return item
        }
        if id.rawValue == "editor" {
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: "在编辑器打开")
            item.label = "编辑器"
            item.paletteLabel = "在编辑器打开"
            item.toolTip = "用编辑器打开当前文件夹或选中项（长按或点箭头可切换默认编辑器）"
            item.target = self
            item.action = #selector(openEditor(_:))
            item.showsIndicator = true
            item.menu = buildEditorMenu(for: nil)
            editorToolbar = item
            return item
        }
        let definitions: [String: (String, String, Selector)] = [
            "sidebar": ("侧边栏", "sidebar.left", #selector(toggleSidebar(_:))),
            "new-folder": ("新建文件夹", "folder.badge.plus", #selector(newFolder(_:))),
            "quick-look": ("快速查看", "eye", #selector(previewFiles(_:))),
            "share": ("共享", "square.and.arrow.up", #selector(shareActive(_:))),
            "stash": ("暂存架", "tray", #selector(showStash(_:))),
            "tasks": ("任务", "checklist", #selector(showTasks(_:)))
        ]
        guard let (label, symbol, action) = definitions[id.rawValue] else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = label; item.paletteLabel = label; item.toolTip = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self; item.action = action
        return item
    }

    func buildLayoutMenu() -> NSMenu {
        let menu = NSMenu()
        let currentLayout = state.workspaces.indices.contains(state.selected) ? state.workspaces[state.selected].layout : 0
        if panes.count > 1, let activeIndex = panes.firstIndex(where: { $0 === active }) {
            let header = NSMenuItem(title: "当前焦点：第 \(activeIndex + 1) / \(panes.count) 栏（按 Tab 或 ⌃1~\(min(panes.count, 9)) 切换）", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for i in 0..<panes.count {
                let focusItem = NSMenuItem(title: "切换到第 \(i + 1) 栏 · \(panes[i].currentURL.lastPathComponent.isEmpty ? "/" : panes[i].currentURL.lastPathComponent)", action: #selector(focusPaneFromMenu(_:)), keyEquivalent: i < 9 ? "\(i + 1)" : "")
                focusItem.keyEquivalentModifierMask = [.control]
                focusItem.tag = i; focusItem.target = self
                focusItem.state = (panes[i] === active) ? .on : .off
                menu.addItem(focusItem)
            }
            menu.addItem(.separator())
        }
        for (index, title) in Self.layoutNames.enumerated() {
            let key: String = index == 0 ? "1" : (index == 1 ? "2" : (index == 5 ? "4" : ""))
            let row = NSMenuItem(title: title, action: #selector(changeLayoutFromMenu(_:)), keyEquivalent: key)
            if !key.isEmpty { row.keyEquivalentModifierMask = [.command, .option] }
            row.tag = index; row.target = self
            row.image = NSImage(systemSymbolName: Self.layoutSymbols[index], accessibilityDescription: title)
            row.state = currentLayout == index ? .on : .off
            menu.addItem(row)
        }
        menu.addItem(.separator())
        let defaultIdx = defaultWorkspaceLayout
        let defaultSubItem = NSMenuItem(title: "新建工作区默认布局（当前：\(Self.layoutNames[defaultIdx])）", action: nil, keyEquivalent: "")
        defaultSubItem.image = NSImage(systemSymbolName: Self.layoutSymbols[defaultIdx], accessibilityDescription: nil)
        defaultSubItem.submenu = buildDefaultWorkspaceLayoutMenu()
        menu.addItem(defaultSubItem)

        let saveCurrentAsDefault = NSMenuItem(title: "将当前布局（\(Self.layoutNames[currentLayout])）设为新建默认", action: #selector(setCurrentLayoutAsDefaultForNewWorkspace(_:)), keyEquivalent: "")
        saveCurrentAsDefault.target = self
        saveCurrentAsDefault.image = NSImage(systemSymbolName: "checkmark.seal", accessibilityDescription: nil)
        saveCurrentAsDefault.state = (currentLayout == defaultIdx) ? .on : .off
        menu.addItem(saveCurrentAsDefault)
        return menu
    }

    func buildDefaultWorkspaceLayoutMenu() -> NSMenu {
        let sub = NSMenu(title: "新建工作区默认布局")
        let defaultIdx = defaultWorkspaceLayout
        let header = NSMenuItem(title: "选择点击「+ 新建」或按 ⌘T 时默认使用的分栏布局：", action: nil, keyEquivalent: "")
        header.isEnabled = false
        sub.addItem(header)
        for (index, title) in Self.layoutNames.enumerated() {
            let item = NSMenuItem(title: index == 5 ? "\(title)（2×2 宫格）" : title, action: #selector(selectDefaultWorkspaceLayoutFromMenu(_:)), keyEquivalent: "")
            item.tag = index
            item.target = self
            item.image = NSImage(systemSymbolName: Self.layoutSymbols[index], accessibilityDescription: title)
            item.state = (defaultIdx == index) ? .on : .off
            sub.addItem(item)
        }
        return sub
    }

    @objc func selectDefaultWorkspaceLayoutFromMenu(_ sender: NSMenuItem) {
        defaultWorkspaceLayout = sender.tag
        footer.stringValue = "✓ 已设置新建工作区默认布局为「\(Self.layoutNames[defaultWorkspaceLayout])」"
    }

    @objc func setCurrentLayoutAsDefaultForNewWorkspace(_ sender: Any?) {
        let currentLayout = state.workspaces.indices.contains(state.selected) ? min(max(state.workspaces[state.selected].layout, 0), Self.layoutNames.count - 1) : 5
        defaultWorkspaceLayout = currentLayout
        footer.stringValue = "✓ 已将「\(Self.layoutNames[currentLayout])」设为新建工作区默认布局"
    }

    @objc func focusPaneFromMenu(_ sender: NSMenuItem) {
        guard panes.indices.contains(sender.tag) else { return }
        let pane = panes[sender.tag]
        activate(pane); pane.focusFiles()
    }
    @objc func filterActivePane(_ sender: NSSearchField) { active?.setFilter(sender.stringValue) }
    @objc func changeViewMode(_ sender: NSSegmentedControl) { active?.setViewMode(sender.selectedSegment) }
    @objc func changeLayoutFromMenu(_ sender: NSMenuItem) { layoutPicker.selectItem(at: sender.tag); changeLayout(layoutPicker) }
    @objc func shareActive(_ sender: Any?) { share() }
    @objc func toggleSidebar(_ sender: Any?) { sidebar.isHidden.toggle(); body.adjustSubviews(); equalizePanels() }
    func updateToolbarState() {
        viewModeControl?.selectedSegment = active?.viewMode ?? 0
        toolbarSearch?.stringValue = active?.filterText ?? ""
        let currentLayout = state.workspaces.indices.contains(state.selected) ? min(max(state.workspaces[state.selected].layout, 0), Self.layoutNames.count - 1) : 0
        layoutToolbar?.image = NSImage(systemSymbolName: Self.layoutSymbols[currentLayout], accessibilityDescription: "窗格布局")
        let activePaneInfo: String
        if let active, let idx = panes.firstIndex(where: { $0 === active }) {
            activePaneInfo = " · 当前第 \(idx + 1)/\(panes.count) 栏"
        } else {
            activePaneInfo = ""
        }
        layoutToolbar?.toolTip = "窗格布局：\(Self.layoutNames[currentLayout])\(activePaneInfo)"
        layoutToolbar?.menu = buildLayoutMenu()
        terminalToolbar?.menu = buildTerminalMenu(for: nil)
        editorToolbar?.menu = buildEditorMenu(for: nil)
        if let prefTerm = ExternalAppDetector.preferredTerminal {
            terminalToolbar?.toolTip = "用 \(prefTerm.name) 在当前路径打开终端（点击箭头切换终端）"
        }
        if let prefEd = ExternalAppDetector.preferredEditor {
            editorToolbar?.toolTip = "用 \(prefEd.name) 打开当前目录或选中项（点击箭头切换编辑器）"
        }
    }
}

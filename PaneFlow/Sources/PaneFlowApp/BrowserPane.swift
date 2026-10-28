import AppKit
import Quartz
import PaneFlowCore

private final class GalleryPreviewHost: NSView {
    var onWindowChanged: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChanged?()
    }
}

private final class GalleryPreviewView: QLPreviewView {
    private var hasJoinedWindow = false
    private(set) var isClosed = false

    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window != nil, newWindow !== window { close() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        if let window {
            hasJoinedWindow = true
            NotificationCenter.default.addObserver(self, selector: #selector(previewWindowWillClose(_:)), name: NSWindow.willCloseNotification, object: window)
        }
    }

    @objc private func previewWindowWillClose(_ notification: Notification) { close() }

    override func close() {
        // Use one explicit owner: Quick Look activates only after joining a window.
        guard hasJoinedWindow, !isClosed else { return }
        isClosed = true
        super.close()
    }
}

final class AddressFieldEditor: NSTextView {
    var onDidPasteText: ((String) -> Void)?

    override func paste(_ sender: Any?) { paste(from: .general) }

    func paste(from pasteboard: NSPasteboard) {
        if let raw = pasteboard.string(forType: .string), !raw.isEmpty {
            if PathInput.isCompletePath(raw) {
                self.string = raw
                self.setSelectedRange(NSRange(location: 0, length: (raw as NSString).length))
                DispatchQueue.main.async { [weak self] in
                    self?.onDidPasteText?(raw)
                }
                return
            }
        } else if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
                  let firstURL = urls.first {
            let path = firstURL.path
            self.string = path
            self.setSelectedRange(NSRange(location: 0, length: (path as NSString).length))
            DispatchQueue.main.async { [weak self] in
                self?.onDidPasteText?(path)
            }
            return
        }
        // Read the supplied board even for normal text insertion; tests must never fall back to
        // the user's general clipboard, and partial paths retain the normal editing behavior.
        _ = readSelection(from: pasteboard)
        let currentText = self.string
        DispatchQueue.main.async { [weak self] in
            self?.onDidPasteText?(currentText)
        }
    }
}

final class AddressTextFieldCell: NSTextFieldCell {
    private let customEditor: AddressFieldEditor = {
        let editor = AddressFieldEditor()
        editor.isFieldEditor = true
        return editor
    }()

    var onDidPasteText: ((String) -> Void)? {
        didSet { customEditor.onDidPasteText = onDidPasteText }
    }

    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        customEditor.onDidPasteText = onDidPasteText
        return customEditor
    }
}

final class AddressTextField: NSTextField {
    var onFocusAddress: (() -> Void)?
    var onDidPasteText: ((String) -> Void)? {
        didSet { (cell as? AddressTextFieldCell)?.onDidPasteText = onDidPasteText }
    }

    override class var cellClass: AnyClass? {
        get { AddressTextFieldCell.self }
        set {}
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let customCell = AddressTextFieldCell(textCell: "")
        customCell.isEditable = true
        customCell.isSelectable = true
        customCell.isScrollable = true
        customCell.wraps = false
        customCell.lineBreakMode = .byTruncatingHead
        self.cell = customCell
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        let wasFirstResponder = (window?.firstResponder as? NSView)?.isDescendant(of: self) == true
        if !wasFirstResponder {
            onFocusAddress?()
        }
        super.mouseDown(with: event)
        if !wasFirstResponder {
            currentEditor()?.selectAll(nil)
            DispatchQueue.main.async { [weak self] in
                self?.currentEditor()?.selectAll(nil)
            }
        }
    }
}

final class BrowserPane: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSMenuDelegate, QLPreviewPanelDataSource, QLPreviewPanelDelegate, NSCollectionViewDataSource, NSCollectionViewDelegate {
    private(set) var currentURL: URL
    var onActivate: ((BrowserPane) -> Void)?
    var onDirectoryChange: ((URL) -> Void)?
    var onAction: ((String, BrowserPane) -> Void)?
    var onOpenFiles: (([URL]) -> Void)?
    var onDropURLs: (([URL], URL, Bool) -> Void)?
    var selectedURLs: [URL] {
        if mode == 1 { return icons.selectionIndexPaths.sorted { $0.item < $1.item }.compactMap { visible.indices.contains($0.item) ? visible[$0.item].url : nil } }
        if mode == 2 { return columns.selectedURLs }
        return table.selectedRowIndexes.compactMap { visible.indices.contains($0) ? visible[$0].url : nil }
    }
    private(set) var tabs: [PaneTabState]
    private(set) var selectedTab = 0
    private(set) var paneIndex = 0
    private(set) var totalPanes = 1
    private let cardView = NSView()
    private let tabBar = NSStackView()
    private let tabScroll = NSScrollView()
    private var tagResultTask: Task<Void, Never>?
    private var tagResultsReceived = false
    private var tagQuery: NSMetadataQuery?
    private var tagObservers: [NSObjectProtocol] = []
    private(set) var selectedTag: String?
    var onTabsChanged: (() -> Void)?
    var onTagsDiscovered: (([String]) -> Void)?
    private var entries: [FileEntry] = []
    private var visible: [FileEntry] = []
    private(set) var history: [URL] = []
    private(set) var forward: [URL] = []
    private var scanTask: Task<Void, Never>?
    private var filterTask: Task<Void, Never>?
    private var generation = UUID()
    private var watcher: DirectoryWatcher?
    private(set) var hidden = false
    private var sort: FileSort = .name
    private var ascending = true
    private var pendingRestoredSelection: Set<URL>?
    private var restoringSelection = false
    private var updatingSortIndicator = false
    private var selectionRevision = 0
    var pendingSelectURL: URL?
    private var handlingPathReturn = false
    private let table = FileTable()
    private let tableScroll = NSScrollView()
    private let icons = FileIconCollection()
    private let iconScroll = NSScrollView()
    private let modePicker = NSPopUpButton()
    private let displayHost = NSView()
    private var preview: GalleryPreviewView?
    private let previewHost = GalleryPreviewHost()
    private let columns = ColumnBrowserView()
    private var mode = 0
    private let addressBarContainer = NSView()
    private let pathField = AddressTextField()
    private let copyInlineButton = NSButton()
    private let headerSurface = NSVisualEffectView()
    private let paneBadge = NSButton()
    private let folderImage = NSImageView()
    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private var activePane = false
    private let filter = NSSearchField()
    private let status = NSTextField(labelWithString: "")
    private let heading = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private var previewURLs: [URL] = []
    private static let dateFormatter: DateFormatter = { let f = DateFormatter(); f.dateStyle = .short; f.timeStyle = .short; return f }()

    init(url: URL, tabs: [PaneTabState]? = nil, selectedTab: Int = 0) {
        let saved = tabs?.filter { !$0.path.isEmpty } ?? []
        self.tabs = saved.isEmpty ? [PaneTabState(path: url.path)] : saved
        self.selectedTab = min(max(0, selectedTab), self.tabs.count - 1)
        let selected = self.tabs[self.selectedTab]
        currentURL = URL(fileURLWithPath: selected.path)
        history = selected.history.map { URL(fileURLWithPath: $0) }
        forward = selected.forward.map { URL(fileURLWithPath: $0) }
        selectedTag = selected.tag
        sort = selected.sort.flatMap(FileSort.init(rawValue:)) ?? .name
        ascending = selected.ascending ?? true
        hidden = selected.hidden ?? false
        mode = selected.tag != nil && selected.mode == 2 ? 0 : min(max(0, selected.mode), 3)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { scanTask?.cancel(); filterTask?.cancel(); watcher?.cancel(); preview?.close(); stopTagSearch() }

    override func loadView() {
        let surface = ContentSurface()
        surface.onWidthChange = { [weak self] width in self?.updateVisibleColumns(width: width) }
        surface.onAppearanceChange = { [weak self] in self?.updateActiveAppearance() }
        view = surface
        view.wantsLayer = true

        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 12
        cardView.layer?.cornerCurve = .continuous
        cardView.layer?.masksToBounds = true
        cardView.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        cardView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(cardView)
        NSLayoutConstraint.activate([
            cardView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 5),
            cardView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -5),
            cardView.topAnchor.constraint(equalTo: view.topAnchor, constant: 5),
            cardView.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -5)
        ])

        paneBadge.bezelStyle = .inline
        paneBadge.isBordered = false
        paneBadge.wantsLayer = true
        paneBadge.layer?.cornerRadius = 6.5
        paneBadge.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        paneBadge.target = self
        paneBadge.action = #selector(badgeClicked)
        paneBadge.heightAnchor.constraint(equalToConstant: 22).isActive = true
        paneBadge.setContentHuggingPriority(.required, for: .horizontal)
        paneBadge.setContentCompressionResistancePriority(.required, for: .horizontal)

        let back = button("chevron.left", "后退 ⌘[", #selector(backPressed))
        backButton.image = back.image; backButton.target = self; backButton.action = #selector(backPressed)
        backButton.imagePosition = .imageOnly; backButton.widthAnchor.constraint(equalToConstant: 22).isActive = true; backButton.isBordered = false; backButton.toolTip = "后退 ⌘["; backButton.setAccessibilityLabel("后退")
        let next = button("chevron.right", "前进 ⌘]", #selector(forwardPressed))
        forwardButton.image = next.image; forwardButton.target = self; forwardButton.action = #selector(forwardPressed)
        forwardButton.imagePosition = .imageOnly; forwardButton.widthAnchor.constraint(equalToConstant: 22).isActive = true; forwardButton.isBordered = false; forwardButton.toolTip = "前进 ⌘]"; forwardButton.setAccessibilityLabel("前进")
        let up = button("arrow.up", "上一级 ⌘↑", #selector(upPressed))
        let terminalBtn = button("terminal", "在此栏打开终端", #selector(paneTerminalPressed))
        let editorBtn = button("chevron.left.forwardslash.chevron.right", "用编辑器打开此栏", #selector(paneEditorPressed))
        let reload = button("arrow.clockwise", "刷新 ⇧⌘R", #selector(reloadPressed))

        modePicker.addItems(withTitles: ["列表", "图标", "分栏", "画廊"])
        modePicker.controlSize = .small; modePicker.target = self; modePicker.action = #selector(modeChanged); modePicker.selectItem(at: mode)

        folderImage.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
        folderImage.imageScaling = .scaleProportionallyUpOrDown
        folderImage.translatesAutoresizingMaskIntoConstraints = false
        folderImage.widthAnchor.constraint(equalToConstant: 15).isActive = true
        folderImage.heightAnchor.constraint(equalToConstant: 15).isActive = true

        pathField.font = .systemFont(ofSize: 12, weight: .regular)
        pathField.isBordered = false
        pathField.drawsBackground = false
        pathField.focusRingType = .none
        pathField.lineBreakMode = .byTruncatingHead
        pathField.cell?.isScrollable = true
        pathField.cell?.wraps = false
        pathField.placeholderString = "输入或粘贴文件夹/文件路径，按回车前往（按 Esc 取消）"
        pathField.target = self
        pathField.action = #selector(pathEntered)
        pathField.delegate = self
        pathField.translatesAutoresizingMaskIntoConstraints = false
        pathField.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        pathField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pathField.toolTip = "直接输入/粘贴路径按回车打开，点击右侧按钮复制当前路径"
        pathField.onFocusAddress = { [weak self] in
            self?.handleAddressFieldFocused()
        }
        pathField.onDidPasteText = { [weak self] pastedText in
            self?.handleAddressFieldPasted(pastedText)
        }

        copyInlineButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "复制路径")
        copyInlineButton.bezelStyle = .inline
        copyInlineButton.isBordered = false
        copyInlineButton.contentTintColor = .secondaryLabelColor
        copyInlineButton.target = self
        copyInlineButton.action = #selector(copyCurrentPath(_:))
        copyInlineButton.toolTip = "拷贝当前完整路径 (⌥⌘C)"
        copyInlineButton.translatesAutoresizingMaskIntoConstraints = false
        copyInlineButton.widthAnchor.constraint(equalToConstant: 20).isActive = true
        copyInlineButton.heightAnchor.constraint(equalToConstant: 20).isActive = true

        addressBarContainer.wantsLayer = true
        addressBarContainer.layer?.cornerRadius = 7
        addressBarContainer.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
        addressBarContainer.layer?.borderWidth = 0.5
        addressBarContainer.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
        addressBarContainer.translatesAutoresizingMaskIntoConstraints = false
        addressBarContainer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addressBarContainer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        addressBarContainer.addSubview(folderImage)
        addressBarContainer.addSubview(pathField)
        addressBarContainer.addSubview(copyInlineButton)
        NSLayoutConstraint.activate([
            addressBarContainer.heightAnchor.constraint(equalToConstant: 27),
            folderImage.leadingAnchor.constraint(equalTo: addressBarContainer.leadingAnchor, constant: 8),
            folderImage.centerYAnchor.constraint(equalTo: addressBarContainer.centerYAnchor),
            pathField.leadingAnchor.constraint(equalTo: folderImage.trailingAnchor, constant: 6),
            pathField.trailingAnchor.constraint(equalTo: copyInlineButton.leadingAnchor, constant: -4),
            pathField.centerYAnchor.constraint(equalTo: addressBarContainer.centerYAnchor),
            copyInlineButton.trailingAnchor.constraint(equalTo: addressBarContainer.trailingAnchor, constant: -5),
            copyInlineButton.centerYAnchor.constraint(equalTo: addressBarContainer.centerYAnchor)
        ])

        let tools = NSStackView(views: [paneBadge, backButton, forwardButton, up, addressBarContainer, terminalBtn, editorBtn, reload])
        tools.spacing = 5; tools.distribution = .fill; tools.alignment = .centerY

        filter.placeholderString = "筛选当前目录"
        filter.stringValue = tabs[selectedTab].filter ?? ""
        filter.delegate = self
        filter.sendsSearchStringImmediately = true

        table.delegate = self; table.dataSource = self
        table.style = .inset; table.rowHeight = 26; table.intercellSpacing = NSSize(width: 8, height: 1)
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.target = self; table.doubleAction = #selector(openSelection)
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: false)
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.onActivate = { [weak self] in guard let self else { return }; self.onActivate?(self) }
        table.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        for (id, title, width) in [("name", "名称", 280.0), ("size", "大小", 85.0), ("modified", "修改时间", 135.0), ("kind", "种类", 85.0), ("tags", "标签", 110.0)] {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); col.title = title; col.width = width; col.minWidth = 55
            if id != "tags" { col.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true) }
            table.addTableColumn(col)
        }

        let context = NSMenu(); context.autoenablesItems = false
        context.delegate = self
        populateDefaultContextMenu(context)
        table.menu = context

        tableScroll.hasVerticalScroller = true; tableScroll.hasHorizontalScroller = true; tableScroll.documentView = table; tableScroll.borderType = .noBorder; tableScroll.autohidesScrollers = true
        let flow = NSCollectionViewFlowLayout(); flow.itemSize = NSSize(width: 112, height: 104); flow.minimumInteritemSpacing = 8; flow.minimumLineSpacing = 8; flow.sectionInset = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        icons.frame = NSRect(x: 0, y: 0, width: 450, height: 100); icons.autoresizingMask = [.width]
        icons.collectionViewLayout = flow; icons.dataSource = self; icons.delegate = self; icons.isSelectable = true; icons.allowsMultipleSelection = true
        icons.register(FileIconItem.self, forItemWithIdentifier: NSUserInterfaceItemIdentifier("file"))
        icons.setDraggingSourceOperationMask([.copy, .move], forLocal: false)
        icons.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        icons.registerForDraggedTypes([.fileURL])
        icons.dropTarget = { [weak self] point in
            guard let self else { return nil }
            if let index = self.icons.indexPathForItem(at: point)?.item, self.visible.indices.contains(index),
               self.visible[index].isDirectory, !self.visible[index].isPackage { return self.visible[index].url }
            return self.selectedTag == nil ? self.currentURL : nil
        }
        icons.onDrop = { [weak self] urls, point, move in
            guard let self, let target = self.icons.dropTarget?(point) else { return }
            self.onDropURLs?(urls, target, move)
        }
        icons.onActivate = table.onActivate
        icons.onKey = table.onKey
        icons.onOpen = { [weak self] in self?.openSelection() }
        icons.onOpenInNewTab = { [weak self] in self?.openSelectionInNewTab() }
        let iconsMenu = NSMenu(); iconsMenu.autoenablesItems = false; iconsMenu.delegate = self
        icons.menu = iconsMenu

        iconScroll.hasVerticalScroller = true; iconScroll.documentView = icons
        previewHost.isHidden = true
        previewHost.onWindowChanged = { [weak self] in
            guard let self else { return }
            if self.previewHost.window != nil, self.preview?.isClosed == true { self.discardGalleryPreview() }
            self.updateGallery()
        }
        columns.onActivate = table.onActivate
        columns.onUserLocationChange = { [weak self] url in
            guard let self, FileSelection.key(url) != FileSelection.key(self.currentURL) else { return }
            self.history.append(self.currentURL)
            self.forward.removeAll()
        }
        columns.onLocationChange = { [weak self] url in
            guard let self else { return }
            self.currentURL = url; self.saveCurrentTab(); self.rebuildTabs(); self.onTabsChanged?()
            self.pathField.stringValue = url.path
            self.backButton.isEnabled = !self.history.isEmpty; self.forwardButton.isEnabled = !self.forward.isEmpty
            self.heading.stringValue = url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent
            self.updateHeaderFolderIcon(for: url)
            self.onDirectoryChange?(url)
        }
        columns.onOpenFile = { [weak self] url in self?.openItems([url]) }
        columns.onNavigateFolder = { [weak self] url in self?.navigate(url) }
        columns.onOpenInNewTab = { [weak self] url in self?.newTab(url) }
        columns.onAction = { [weak self] action in
            guard let self else { return }
            if action == "quickLook" { self.quickLook() }
            else if action == "goUp" { self.goUp() }
            else { self.onAction?(action, self) }
        }
        columns.onDropURLs = { [weak self] urls, target, move in
            guard let self else { return }
            self.onActivate?(self); self.onDropURLs?(urls, target, move)
        }
        let columnsMenu = NSMenu(); columnsMenu.autoenablesItems = false; columnsMenu.delegate = self
        columns.menuTemplate = columnsMenu

        displayHost.wantsLayer = true
        displayHost.layer?.cornerRadius = 9
        displayHost.layer?.cornerCurve = .continuous
        displayHost.layer?.masksToBounds = true
        let content = NSStackView(views: [previewHost, displayHost]); content.orientation = .vertical; content.distribution = .fill; content.setContentHuggingPriority(.defaultLow, for: .vertical); content.spacing = 6; content.alignment = .leading
        content.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
        previewHost.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -12).isActive = true
        let previewHeight = previewHost.heightAnchor.constraint(equalToConstant: 210); previewHeight.priority = .defaultLow; previewHeight.isActive = true; previewHost.heightAnchor.constraint(greaterThanOrEqualToConstant: 50).isActive = true
        displayHost.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -12).isActive = true
        displayHost.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        display(tableScroll)

        status.font = .systemFont(ofSize: 10.5); status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingMiddle
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        let footer = NSStackView(views: [spinner, status]); footer.spacing = 6

        headerSurface.material = .contentBackground; headerSurface.blendingMode = .withinWindow
        headerSurface.wantsLayer = true
        headerSurface.translatesAutoresizingMaskIntoConstraints = false
        tools.translatesAutoresizingMaskIntoConstraints = false; headerSurface.addSubview(tools)

        let bottom = NSStackView(views: [footer]); bottom.orientation = .vertical
        bottom.alignment = .leading; bottom.spacing = 0

        tabBar.orientation = .horizontal; tabBar.alignment = .centerY; tabBar.spacing = 4
        tabBar.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        tabScroll.drawsBackground = false; tabScroll.hasHorizontalScroller = true; tabScroll.scrollerStyle = .overlay; tabScroll.autohidesScrollers = true
        tabScroll.documentView = tabBar; tabScroll.heightAnchor.constraint(equalToConstant: 32).isActive = true
        rebuildTabs()

        let stack = NSStackView(views: [tabScroll, headerSurface, content, bottom])
        stack.orientation = .vertical; stack.distribution = .fill; stack.spacing = 0
        stack.alignment = .leading; stack.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor), stack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: cardView.topAnchor), stack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor),
            headerSurface.heightAnchor.constraint(equalToConstant: 38),
            tools.leadingAnchor.constraint(equalTo: headerSurface.leadingAnchor, constant: 8),
            tools.trailingAnchor.constraint(equalTo: headerSurface.trailingAnchor, constant: -8),
            tools.centerYAnchor.constraint(equalTo: headerSurface.centerYAnchor),
            bottom.heightAnchor.constraint(equalToConstant: 24)
        ])
        for child in [tabScroll, headerSurface, content, bottom] { child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        footer.widthAnchor.constraint(equalTo: bottom.widthAnchor, constant: -20).isActive = true
        bottom.edgeInsets = NSEdgeInsets(top: 3, left: 10, bottom: 4, right: 10)
        updateSortIndicator()
        setActive(false)
        if mode != 0 {
            modePicker.selectItem(at: mode); modeChanged()
            if mode != 2 { refresh() }
        } else { refresh() }
    }

    private func button(_ symbol: String, _ tooltip: String, _ action: Selector) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)!, target: self, action: action)
        b.bezelStyle = .inline; b.isBordered = false; b.contentTintColor = .secondaryLabelColor; b.toolTip = tooltip; b.setAccessibilityLabel(tooltip); b.widthAnchor.constraint(equalToConstant: 22).isActive = true
        return b
    }

    private func actionPillButton(title: String, symbol: String, tooltip: String, action: Selector) -> NSButton {
        let b = NSButton(title: " " + title, image: NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)!, target: self, action: action)
        b.imagePosition = .imageLeading
        b.bezelStyle = .inline
        b.controlSize = .small
        b.font = .systemFont(ofSize: 10.5, weight: .medium)
        b.toolTip = tooltip
        b.setAccessibilityLabel(tooltip)
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        return b
    }

    private func updateHeaderFolderIcon(for url: URL) {
        if let cached = AppIconCache.shared.cachedIcon(for: url) {
            folderImage.contentTintColor = nil
            folderImage.image = cached
        } else {
            folderImage.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
            folderImage.contentTintColor = activePane ? .controlAccentColor : .tertiaryLabelColor
            AppIconCache.shared.request(url) { [weak self] icon in
                guard let self, self.currentURL.standardizedFileURL == url.standardizedFileURL else { return }
                self.folderImage.contentTintColor = nil
                self.folderImage.image = icon
            }
        }
    }

    func setPanePosition(index: Int, total: Int) {
        paneIndex = index
        totalPanes = max(1, total)
        updateActiveAppearance()
    }

    @objc private func badgeClicked() {
        onActivate?(self)
        focusFiles()
    }

    @objc private func paneTerminalPressed() {
        onActivate?(self)
        onAction?("terminal", self)
    }

    @objc private func paneEditorPressed() {
        onActivate?(self)
        onAction?("editor", self)
    }

    private func saveCurrentTab() {
        guard tabs.indices.contains(selectedTab) else { return }
        tabs[selectedTab] = PaneTabState(path: currentURL.path, history: history.map(\.path), forward: forward.map(\.path), mode: mode, filter: isViewLoaded ? filter.stringValue : tabs[selectedTab].filter, tag: selectedTag, sort: sort.rawValue, ascending: ascending, hidden: hidden)
    }
    func tabSnapshot() -> [PaneTabState] { saveCurrentTab(); return tabs }

    func renameTagReferences(_ oldTag: String, to newTag: String) {
        guard oldTag != newTag else { return }
        saveCurrentTab()
        var changed = false
        for index in tabs.indices where tabs[index].tag == oldTag {
            tabs[index].tag = newTag
            changed = true
        }
        guard changed else { return }
        if selectedTag == oldTag { showTag(newTag) }
        else { rebuildTabs(); onTabsChanged?() }
    }

    func newTab(_ url: URL? = nil, at insertIndex: Int? = nil) {
        saveCurrentTab()
        let newState = PaneTabState(path: (url ?? currentURL).path, mode: mode)
        if let insertIndex, insertIndex >= 0 && insertIndex <= tabs.count {
            tabs.insert(newState, at: insertIndex)
            restoreTab(at: insertIndex)
        } else {
            tabs.append(newState)
            restoreTab(at: tabs.count - 1)
        }
    }

    func duplicateTab(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        saveCurrentTab()
        let copy = tabs[index]
        let targetIndex = min(index + 1, tabs.count)
        tabs.insert(copy, at: targetIndex)
        restoreTab(at: targetIndex)
    }

    func closeOtherTabs(keeping index: Int) {
        guard tabs.indices.contains(index), tabs.count > 1 else { return }
        saveCurrentTab()
        let kept = tabs[index]
        tabs = [kept]
        restoreTab(at: 0)
    }

    func closeTabsToRight(of index: Int) {
        guard tabs.indices.contains(index), index + 1 < tabs.count else { return }
        saveCurrentTab()
        tabs.removeSubrange((index + 1)...)
        if selectedTab >= tabs.count {
            restoreTab(at: tabs.count - 1)
        } else {
            rebuildTabs(); onTabsChanged?()
        }
    }

    func selectTab(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        saveCurrentTab()
        restoreTab(at: index)
    }
    private func restoreTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        // Array mutations may have changed the old selection's index. Load without saving it again.
        let tab = tabs[index]
        stopTagSearch(); selectedTab = index
        currentURL = URL(fileURLWithPath: tab.path)
        history = tab.history.map { URL(fileURLWithPath: $0) }
        forward = tab.forward.map { URL(fileURLWithPath: $0) }
        sort = tab.sort.flatMap(FileSort.init(rawValue:)) ?? .name
        ascending = tab.ascending ?? true
        hidden = tab.hidden ?? false
        pendingRestoredSelection = []
        filter.stringValue = tab.filter ?? ""
        selectedTag = tab.tag
        let restoredMode = tab.tag != nil && tab.mode == 2 ? 0 : min(max(tab.mode, 0), 3)
        let previousMode = mode
        if isViewLoaded {
            restoreVisibleSelection([])
            updateSortIndicator()
            modePicker.selectItem(at: restoredMode); modeChanged()
            if previousMode != 2 && mode != 2 { refresh() }
        } else { mode = restoredMode }
        rebuildTabs(); onDirectoryChange?(currentURL); onTabsChanged?()
    }
    func closeTab(_ index: Int) {
        guard tabs.count > 1, tabs.indices.contains(index) else { return }
        saveCurrentTab(); tabs.remove(at: index)
        if index < selectedTab { selectedTab -= 1 }
        else if index == selectedTab {
            restoreTab(at: min(index, tabs.count - 1))
            return
        }
        rebuildTabs(); onTabsChanged?()
    }
    private func rebuildTabs() {
        guard isViewLoaded else { return }
        tabBar.arrangedSubviews.forEach { tabBar.removeArrangedSubview($0); $0.removeFromSuperview() }
        for (index, tab) in tabs.enumerated() {
            let folderName = URL(fileURLWithPath: tab.path).lastPathComponent.isEmpty ? "/" : URL(fileURLWithPath: tab.path).lastPathComponent
            let tabTitle = (tab.tag?.isEmpty == false) ? " 标签：\(tab.tag!)" : " " + folderName
            let button = PaneTabButton(title: tabTitle, target: self, action: #selector(tabPressed(_:)))
            if let tag = tab.tag, !tag.isEmpty {
                button.image = TagColorHelper.dotImage(for: tag, diameter: 10)
                button.preservesImageColor = true
            } else {
                button.image = NSImage(systemSymbolName: index == selectedTab ? "folder.fill" : "folder", accessibilityDescription: nil)
                button.preservesImageColor = false
            }
            button.imagePosition = .imageLeading
            button.tag = index
            button.state = index == selectedTab ? .on : .off
            button.font = .systemFont(ofSize: 11.5, weight: index == selectedTab ? .semibold : .regular)
            button.toolTip = "\(tab.path)\n（鼠标移入可点击 × 关闭；右键可复制、新建或批量关闭标签页；中键点击直接关闭）"
            button.widthAnchor.constraint(lessThanOrEqualToConstant: 165).isActive = true
            button.onNewTabRight = { [weak self] in self?.onActivate?(self!); self?.newTab(URL(fileURLWithPath: tab.path), at: index + 1) }
            button.onDuplicate = { [weak self] in self?.onActivate?(self!); self?.duplicateTab(index) }
            button.onCopyPath = { [weak self] in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(tab.path, forType: .string)
                self?.status.stringValue = "✓ 已拷贝标签页路径：\(tab.path)"
            }
            if tab.tag == nil {
                button.targetDirectoryURL = URL(fileURLWithPath: tab.path)
                button.onDropURLs = { [weak self] urls, destination, move in
                    guard let self else { return }
                    self.onActivate?(self)
                    self.onDropURLs?(urls, destination, move)
                }
            }
            if tabs.count > 1 {
                button.onClose = { [weak self] in self?.onActivate?(self!); self?.closeTab(index) }
                button.onCloseOthers = { [weak self] in self?.onActivate?(self!); self?.closeOtherTabs(keeping: index) }
            }
            if index + 1 < tabs.count {
                button.onCloseRight = { [weak self] in self?.onActivate?(self!); self?.closeTabsToRight(of: index) }
            }
            tabBar.addArrangedSubview(button)
        }
        let add = NSButton(title: " 新标签", image: NSImage(systemSymbolName: "plus", accessibilityDescription: "新建标签页")!, target: self, action: #selector(addTab(_:)))
        add.imagePosition = .imageLeading
        add.bezelStyle = .inline
        add.isBordered = false
        add.font = .systemFont(ofSize: 11, weight: .medium)
        add.contentTintColor = .secondaryLabelColor
        add.toolTip = "在当前窗格新建标签页 ⌥⌘T"
        tabBar.addArrangedSubview(add)
        tabBar.layoutSubtreeIfNeeded()
        tabBar.frame = NSRect(x: 0, y: 0, width: max(tabBar.fittingSize.width + 16, tabScroll.contentSize.width), height: 32)
    }
    @objc private func addTab(_ sender: Any?) { onActivate?(self); newTab() }
    @objc private func closeCurrentTab(_ sender: Any?) { closeTab(selectedTab) }
    @objc private func tabPressed(_ sender: NSButton) { onActivate?(self); selectTab(sender.tag) }
    func navigate(_ url: URL) { stopTagSearch(); changeDirectory(url, record: true) }
    private func changeDirectory(_ url: URL, record: Bool) {
        stopTagSearch()
        let next = url.standardizedFileURL
        if record && next != currentURL { history.append(currentURL); forward.removeAll() }
        pendingRestoredSelection = []
        currentURL = next; filter.stringValue = ""; saveCurrentTab(); rebuildTabs(); onDirectoryChange?(next); onTabsChanged?()
        if isViewLoaded { refresh() }
    }
    func goBack() { guard let u = history.popLast() else { return }; forward.append(currentURL); changeDirectory(u, record: false) }
    func goForward() { guard let u = forward.popLast() else { return }; history.append(currentURL); changeDirectory(u, record: false) }
    func goUp() {
        if selectedTag != nil {
            navigate(currentURL)
        } else {
            navigate(currentURL.deletingLastPathComponent())
        }
    }
    func toggleHidden() { hidden.toggle(); saveCurrentTab(); onTabsChanged?(); refresh() }

    var displayedAddressURL: URL {
        guard selectedTag != nil else { return currentURL }
        let selected = selectedURLs
        let resultURLs = (visible.isEmpty ? entries : visible).map(\.url)
        let items = selected.isEmpty ? resultURLs : selected
        // A tag result is an item in the listing, not the directory being browsed.
        // For example, a listed Documents/work folder belongs to Documents.
        let parents = items.map { $0.deletingLastPathComponent() }
        return Self.commonDirectory(for: parents) ?? currentURL
    }

    /// A virtual tag listing only has a writable location when its results share one folder.
    var contextDirectoryURL: URL? {
        guard selectedTag != nil else { return currentURL }
        let selection = selectedURLs
        let urls = selection.isEmpty ? visible.map(\.url) : selection
        guard let first = urls.first?.deletingLastPathComponent(),
              urls.allSatisfy({ DropPolicy.canonical($0.deletingLastPathComponent()) == DropPolicy.canonical(first) }) else { return nil }
        return first
    }

    var onContextOperationNotice: ((String) -> Void)?
    var filePasteboard: NSPasteboard = .general
    var defaultFolderAppSetter: ((Bool, @escaping (Bool) -> Void) -> Void)?
    private(set) var lastTagMutationReport: TagMutationReport?

    @discardableResult
    func requireContextDirectory() -> URL? {
        guard let directory = contextDirectoryURL else {
            reportContextNotice("无法确定目标目录：结果来自多个文件夹或没有结果，请先进入目标文件夹。")
            return nil
        }
        return directory
    }

    func reportContextNotice(_ message: String) {
        status.stringValue = message
        status.toolTip = message
        onContextOperationNotice?(message)
    }

    /// Resolve once for toolbar buttons and context-menu application submenus.
    var targetDirectoryForTerminal: URL {
        if selectedURLs.count == 1, let first = selectedURLs.first,
           let values = try? first.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
           values.isDirectory == true && values.isPackage != true {
            return first
        }
        let target = displayedAddressURL
        if let values = try? target.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
           values.isDirectory == true && values.isPackage != true {
            return target
        }
        return target.deletingLastPathComponent()
    }

    var targetURLsForEditor: [URL] {
        let selection = selectedURLs
        return selection.isEmpty ? [displayedAddressURL] : selection
    }

    static func commonDirectory(for urls: [URL]) -> URL? {
        guard let first = urls.first else { return nil }
        var commonComponents = first.standardizedFileURL.pathComponents
        for url in urls.dropFirst() {
            let components = url.standardizedFileURL.pathComponents
            let limit = min(commonComponents.count, components.count)
            var matchCount = 0
            while matchCount < limit && commonComponents[matchCount] == components[matchCount] {
                matchCount += 1
            }
            commonComponents = Array(commonComponents.prefix(matchCount))
            if commonComponents.isEmpty { return nil }
        }
        let path = NSString.path(withComponents: commonComponents)
        return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
    }

    func updateAddressFieldForCurrentContext() {
        guard isViewLoaded else { return }
        let targetURL = displayedAddressURL
        if pathField.currentEditor() == nil {
            pathField.stringValue = targetURL.path
        }
        if selectedTag != nil {
            onDirectoryChange?(targetURL)
        }
    }

    private func handleAddressFieldFocused() {
        onActivate?(self)
        let currentPath = displayedAddressURL.path
        pathField.stringValue = currentPath
        if let editor = pathField.currentEditor() {
            editor.string = currentPath
        }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            addressBarContainer.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            addressBarContainer.layer?.borderWidth = 1.5
            addressBarContainer.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.8).cgColor
        }

        status.stringValue = "可直接输入或按 ⌘V 粘贴路径自动跳转"
    }

    private func handleAddressFieldPasted(_ pastedText: String) {
        guard !pastedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        pathField.stringValue = pastedText
        _ = enterDirectoryPath(pastedText)
    }

    private func flashCopyInlineIcon() {
        copyInlineButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "已复制")
        copyInlineButton.contentTintColor = .systemGreen
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyInlineButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "复制路径")
            self?.copyInlineButton.contentTintColor = .secondaryLabelColor
        }
    }

    func focusPath() {
        handleAddressFieldFocused()
        view.window?.makeFirstResponder(pathField)
        pathField.selectText(nil)
    }

    func cancelPathEditing() {
        pathField.stringValue = displayedAddressURL.path
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            addressBarContainer.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
            addressBarContainer.layer?.borderWidth = 0.5
            addressBarContainer.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
        }
    }

    func focusFiles() {
        _ = view; onActivate?(self)
        if mode == 2 { columns.focusFiles() }
        else { view.window?.makeFirstResponder(mode == 1 ? icons : table) }
    }
    func selectAllFiles() { if mode == 1 { icons.selectAll(nil) } else if mode == 2 { columns.selectAllFiles() } else { table.selectAll(nil) } }
    func setFilter(_ text: String) { filter.stringValue = text; saveCurrentTab(); onTabsChanged?(); applyFilter() }

    func refresh() {
        guard isViewLoaded else { return }
        if let tag = selectedTag { showTag(tag); return }
        scanTask?.cancel(); filterTask?.cancel(); watcher?.cancel(); watcher = nil
        let token = UUID(); generation = token
        let url = currentURL, showHidden = hidden, sort = self.sort, ascending = self.ascending
        pathField.stringValue = url.path
        backButton.isEnabled = !history.isEmpty; forwardButton.isEnabled = !forward.isEmpty
        heading.stringValue = url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent
        updateHeaderFolderIcon(for: url)
        if mode == 2 {
            let refreshColumns = pendingSelectURL == nil && pendingRestoredSelection == nil
                && columns.directoryURL.map(FileSelection.key) == FileSelection.key(url)
            let selection = pendingSelectURL.map { Set([FileSelection.key($0)]) }
                ?? pendingRestoredSelection ?? Set(selectedURLs.map(FileSelection.key))
            pendingSelectURL = nil
            pendingRestoredSelection = nil
            entries = []; visible = []; spinner.stopAnimation(nil)
            columns.showHidden = hidden; columns.sort = sort; columns.ascending = ascending
            if refreshColumns { columns.refresh() }
            else { columns.open(url, selecting: selection) }
            columns.setFilter(filter.stringValue)
            status.stringValue = "分栏 · 单击文件夹向右展开（⌘+双击文件夹在新标签页打开）"; return
        }
        let oldSelection = pendingSelectURL.map { Set([FileSelection.key($0)]) }
            ?? pendingRestoredSelection ?? Set(selectedURLs.map(FileSelection.key))
        pendingRestoredSelection = oldSelection
        entries = []; visible = []; reloadViews(preserving: [])
        status.stringValue = "正在读取目录…"; spinner.startAnimation(nil)
        scanTask = Task { [weak self] in
            do {
                let result = try await DirectoryScanner.scan(url, showHidden: showHidden, sort: sort, ascending: ascending)
                guard let self, !Task.isCancelled, self.generation == token else { return }
                self.entries = result
                for entry in result {
                    if AppIconCache.isApplicationBundle(entry.url) || entry.isPackage {
                        AppIconCache.shared.request(entry.url) { _ in }
                    }
                    if !entry.tags.isEmpty {
                        TagColorHelper.harvestFinderTags(from: entry.url)
                    }
                }
                self.onTagsDiscovered?(Array(Set(result.flatMap(\.tags))))
                // Filtering may finish asynchronously; restore after the final visible list exists.
                self.applyFilter(preserving: oldSelection)
                let panePrefix = self.totalPanes > 1 ? "第 \(self.paneIndex + 1)/\(self.totalPanes) 栏 · " : ""
                self.status.stringValue = "\(panePrefix)\(result.count) 项\(showHidden ? " · 显示隐藏项目" : "")"
                self.spinner.stopAnimation(nil)
                self.watcher = try? DirectoryWatcher(url: url) { [weak self] in self?.refresh() }
            } catch {
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.spinner.stopAnimation(nil); self.status.stringValue = error.localizedDescription
            }
        }
    }

    private func applyFilter(preserving selection: Set<URL>? = nil) {
        filterTask?.cancel()
        let query = filter.stringValue, source = entries, token = generation
        if mode == 2 { columns.setFilter(query); return }
        let wanted = selection ?? pendingRestoredSelection ?? Set(selectedURLs.map(FileSelection.key))
        let selectionRevision = self.selectionRevision
        pendingRestoredSelection = wanted
        let panePrefix = totalPanes > 1 ? "第 \(paneIndex + 1)/\(totalPanes) 栏 · " : ""
        if query.isEmpty {
            visible = source
            reloadViews(preserving: wanted)
            pendingRestoredSelection = nil
            pendingSelectURL = nil
            updateAddressFieldForCurrentContext()
            status.stringValue = "\(panePrefix)\(visible.count) 项\(hidden ? " · 显示隐藏项目" : "")"
            return
        }
        filterTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { source.filter { $0.name.localizedCaseInsensitiveContains(query) } }.value
            guard let self, !Task.isCancelled, self.generation == token, self.filter.stringValue == query else { return }
            let prefix = self.totalPanes > 1 ? "第 \(self.paneIndex + 1)/\(self.totalPanes) 栏 · " : ""
            let finalSelection = self.selectionRevision == selectionRevision ? wanted : Set(self.selectedURLs.map(FileSelection.key))
            self.visible = result
            self.reloadViews(preserving: finalSelection)
            self.pendingRestoredSelection = nil
            self.pendingSelectURL = nil
            self.updateAddressFieldForCurrentContext()
            self.status.stringValue = "\(prefix)\(result.count) / \(source.count) 项"
        }
    }
    func controlTextDidChange(_ obj: Notification) { if obj.object as AnyObject? === filter { applyFilter() } }
    func controlTextDidBeginEditing(_ obj: Notification) { onActivate?(self) }
    func controlTextDidEndEditing(_ obj: Notification) {
        if obj.object as AnyObject? === pathField, !handlingPathReturn {
            let input = pathField.stringValue
            if !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, input != displayedAddressURL.path, enterDirectoryPath(input) {
                return
            }
            cancelPathEditing()
        }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if control === pathField {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                pathField.stringValue = textView.string
                pathEntered()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                handlingPathReturn = true
                defer { handlingPathReturn = false }
                cancelPathEditing()
                focusFiles()
                return true
            }
        }
        return false
    }

    @objc private func backPressed() { onActivate?(self); goBack() }
    @objc private func forwardPressed() { onActivate?(self); goForward() }
    @objc private func upPressed() { onActivate?(self); goUp() }
    @objc private func reloadPressed() { onActivate?(self); refresh() }

    func enterDirectoryPath(_ text: String) -> Bool {
        guard let url = PathInput.existingURL(from: text, relativeTo: currentURL) else {
            if let tag = PathInput.tagName(from: text) {
                showTag(tag)
                cancelPathEditing()
                focusFiles()
                return true
            }
            return false
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        let isPkg = (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
        if isDirectory.boolValue && !isPkg {
            navigate(URL(fileURLWithPath: url.path, isDirectory: true))
        } else {
            pendingSelectURL = URL(fileURLWithPath: url.path, isDirectory: isDirectory.boolValue).standardizedFileURL
            navigate(URL(fileURLWithPath: url.path).deletingLastPathComponent())
        }
        cancelPathEditing()
        focusFiles()
        return true
    }

    @objc private func pathEntered() {
        handlingPathReturn = true
        defer { handlingPathReturn = false }
        let input = pathField.stringValue
        if input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cancelPathEditing()
            return
        }
        guard enterDirectoryPath(input) else {
            let alert = NSAlert()
            alert.messageText = "无法打开路径"
            alert.informativeText = "路径「\(input)」不存在或不可访问。"
            alert.runModal()
            cancelPathEditing()
            return
        }
    }

    @objc private func copyCurrentPath(_ sender: Any?) {
        copyCurrentPath(to: .general)
    }
    func copyCurrentPath(to pasteboard: NSPasteboard) {
        onActivate?(self)
        let targetPath = displayedAddressURL.path
        pasteboard.clearContents()
        pasteboard.setString(targetPath, forType: .string)
        flashCopyInlineIcon()
        status.stringValue = "✓ 已拷贝路径：\(targetPath)"
    }
    @objc private func copyEscapedCurrentPath(_ sender: Any?) {
        onActivate?(self)
        let escaped = Self.shellEscaped(displayedAddressURL.path)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(escaped, forType: .string)
        status.stringValue = "✓ 已拷贝终端转义路径：\(escaped)"
    }
    static func shellEscaped(_ path: String) -> String {
        if !path.contains(where: { " \t\n\"'\\$&|;<>()*?[]{}!#`~".contains($0) }) { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    @objc private func editPath(_ sender: Any?) { focusPath() }

    private func updateVisibleColumns(width: CGFloat) {
        for (key, threshold) in [("size", 300.0), ("modified", 430.0), ("kind", 620.0), ("tags", 760.0)] {
            if let column = table.tableColumn(withIdentifier: .init(key)), column.isHidden != (width < threshold) { column.isHidden = width < threshold }
        }
        let fixedWidth = table.tableColumns.filter { !$0.isHidden && $0.identifier.rawValue != "name" }.reduce(CGFloat(0)) { $0 + $1.width }
        if let name = table.tableColumn(withIdentifier: .init("name")) {
            name.width = max(120, width - fixedWidth - 36)
        }
        table.sizeToFit()
        table.headerView?.needsDisplay = true
    }
    var visibleColumnKeys: [String] { table.tableColumns.filter { !$0.isHidden }.map { $0.identifier.rawValue } }
    var viewMode: Int { mode }
    var filterText: String { filter.stringValue }
    func setViewMode(_ value: Int) { setDiagnosticView(value) }

    func setActive(_ isActive: Bool) {
        activePane = isActive
        updateActiveAppearance()
    }

    private func updateActiveAppearance() {
        guard isViewLoaded else { return }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            let badgeTitle: String
            if totalPanes > 1 {
                badgeTitle = activePane ? " ● 栏 \(paneIndex + 1) " : " 栏 \(paneIndex + 1) "
            } else {
                badgeTitle = " ● 主栏 "
            }
            let attr = NSAttributedString(string: badgeTitle, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: activePane ? .semibold : .medium),
                .foregroundColor: activePane ? NSColor.controlAccentColor : NSColor.secondaryLabelColor
            ])
            paneBadge.attributedTitle = attr
            paneBadge.layer?.backgroundColor = (activePane
                ? NSColor.controlAccentColor.withAlphaComponent(0.14)
                : NSColor.labelColor.withAlphaComponent(0.06)).cgColor
            paneBadge.toolTip = activePane ? "当前焦点在第 \(paneIndex + 1) 栏（共 \(totalPanes) 栏，按 Tab 切换）" : "点击切换到第 \(paneIndex + 1) 栏（按 ⌃\(paneIndex + 1) 或 Tab 切换）"

            heading.textColor = activePane ? .labelColor : .secondaryLabelColor
            headerSurface.state = activePane ? .active : .inactive
            headerSurface.layer?.backgroundColor = (activePane ? NSColor.controlAccentColor.withAlphaComponent(0.04) : NSColor.clear).cgColor

            let isEditingPath = (view.window?.firstResponder as? NSView)?.isDescendant(of: pathField) == true
            if isEditingPath {
                addressBarContainer.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
                addressBarContainer.layer?.borderWidth = 1.5
                addressBarContainer.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.8).cgColor
            } else {
                addressBarContainer.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
                addressBarContainer.layer?.borderWidth = 0.5
                addressBarContainer.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
            }

            displayHost.wantsLayer = true
            displayHost.layer?.cornerRadius = 9
            displayHost.layer?.cornerCurve = .continuous
            displayHost.layer?.masksToBounds = true
            displayHost.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            displayHost.layer?.borderWidth = 0.5
            displayHost.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor

            cardView.wantsLayer = true
            cardView.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            cardView.layer?.cornerRadius = 12
            cardView.layer?.cornerCurve = .continuous
            cardView.layer?.masksToBounds = true
            cardView.layer?.borderWidth = activePane ? 1.8 : 1.0
            cardView.layer?.borderColor = (activePane
                ? NSColor.controlAccentColor.withAlphaComponent(0.75)
                : NSColor.labelColor.withAlphaComponent(0.12)).cgColor
            headerSurface.toolTip = activePane ? "当前操作栏目（第 \(paneIndex + 1) 栏）" : "点击激活第 \(paneIndex + 1) 栏"
        }
        tabBar.arrangedSubviews.forEach { $0.needsDisplay = true }
    }

    func openSelected() {
        openSelection()
    }

    @objc private func openSelection() {
        onActivate?(self)
        openItems(selectedURLs, inNewTabs: FileOpenGesture.requestsNewTab(NSApp.currentEvent))
    }

    func openItems(_ urls: [URL], inNewTabs: Bool = false) {
        guard !urls.isEmpty else { return }
        // Capture all targets before opening folders changes the current tab and its selection.
        let items = urls.map { url -> (URL, Bool) in
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            return (url, values?.isDirectory == true && values?.isPackage != true)
        }
        let files = items.filter { !$0.1 }.map { $0.0 }
        if !files.isEmpty {
            if let onOpenFiles { onOpenFiles(files) }
            else {
                let failed = files.filter { !NSWorkspace.shared.open($0) }
                if !failed.isEmpty { status.stringValue = "无法打开：" + failed.map(\.lastPathComponent).joined(separator: "、") }
            }
        }
        for (url, isFolder) in items where isFolder {
            if inNewTabs || items.count > 1 { newTab(url) }
            else { navigate(url) }
        }
    }

    private func openSelectionInNewTab() {
        onActivate?(self)
        openItems(selectedURLs, inNewTabs: true)
    }

    // MARK: - Rich Context Menu

    private func populateDefaultContextMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let sections: [[(String, String, String, String, NSEvent.ModifierFlags)]] = [
            [
                ("打开", "open", "arrow.up.right.square", "\u{f701}", [.command]),
                ("在新标签页中打开文件夹", "newTabSelection", "plus.square.on.square", "t", [.command, .option]),
                ("快速查看", "quickLook", "eye", " ", [])
            ],
            [
                ("拷贝", "copy", "doc.on.doc", "c", [.command]),
                ("剪切", "cut", "scissors", "x", [.command]),
                ("粘贴", "paste", "doc.on.clipboard", "v", [.command]),
                ("拷贝文件路径", "copyPath", "link", "c", [.command, .option]),
                ("重新命名…", "rename", "pencil", "\r", []),
                ("制作副本", "duplicate", "plus.square.on.square", "d", [.command])
            ],
            [
                ("新建文件夹…", "newFolder", "folder.badge.plus", "n", [.command, .shift]),
                ("新建文件…", "newFile", "doc.badge.plus", "n", [.command, .option]),
                ("压缩为 ZIP…", "zip", "archivebox", "", []),
                ("计算 SHA-256", "hash", "number", "", []),
                ("编辑标签…", "tags", "tag", "", []),
                ("加入暂存架", "stash", "tray", "s", [.command, .shift])
            ],
            [
                ("在此处打开终端", "terminal", "terminal", "", []),
                ("用编辑器打开…", "editor", "chevron.left.forwardslash.chevron.right", "", []),
                ("在访达中显示", "reveal", "folder", "", []),
                ("显示简介", "info", "info.circle", "i", [.command]),
                ("移到废纸篓…", "trash", "trash", "\u{8}", [.command])
            ]
        ]
        for (idx, section) in sections.enumerated() {
            if idx > 0 { menu.addItem(.separator()) }
            for (title, action, symbol, key, mask) in section {
                menu.addItem(makeMenuItem(title: title, action: action, symbol: symbol, key: key, mask: mask))
            }
        }
    }

    private func makeMenuItem(title: String, action: String, symbol: String, key: String = "", mask: NSEvent.ModifierFlags = []) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(contextAction(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = mask
        item.representedObject = action
        item.target = self
        if !symbol.isEmpty {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        }
        return item
    }

    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()
        let selection = selectedURLs
        let clipboardHasFiles = filePasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        let canPaste = selectedTag == nil && clipboardHasFiles

        if !selection.isEmpty {
            let singleURL = selection.count == 1 ? selection[0] : nil
            let isSingleFolder: Bool = {
                guard let u = singleURL, let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else { return false }
                return v.isDirectory == true && v.isPackage != true
            }()

            // 1. Top Quick Tag Color Bar
            let existingTags = selection.reduce(into: Set((try? selection[0].resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? [])) { common, url in
                common.formIntersection((try? url.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? [])
            }
            let tagBarItem = NSMenuItem()
            tagBarItem.view = TagDotBarView(
                activeTags: existingTags,
                hasAnyTags: selection.contains { !((try? $0.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []).isEmpty },
                onToggleTag: { [weak self] tagName in self?.toggleQuickTag(tagName, for: selection) },
                onClearTags: { [weak self] in self?.clearQuickTags(for: selection) }
            )
            menu.addItem(tagBarItem)
            menu.addItem(.separator())

            // 2. Open & Preview Section
            menu.addItem(makeMenuItem(title: selection.count == 1 ? "打开「\(selection[0].lastPathComponent)」" : "打开所选的 \(selection.count) 项", action: "open", symbol: "arrow.up.right.square", key: "\u{f701}", mask: [.command]))
            if isSingleFolder {
                menu.addItem(makeMenuItem(title: "在当前栏新标签页打开", action: "newTabSelection", symbol: "plus.square.on.square", key: "t", mask: [.command, .option]))
            }
            menu.addItem(makeMenuItem(title: "快速查看", action: "quickLook", symbol: "eye", key: " ", mask: []))

            if let first = singleURL {
                let openWithItem = NSMenuItem(title: "打开方式", action: nil, keyEquivalent: "")
                openWithItem.image = NSImage(systemSymbolName: "app.badge", accessibilityDescription: nil)
                openWithItem.submenu = buildOpenWithSubmenu(for: first, allTargets: selection)
                menu.addItem(openWithItem)
            } else {
                menu.addItem(makeMenuItem(title: "打开方式…", action: "openWith", symbol: "app.badge"))
            }
            menu.addItem(makeMenuItem(title: "共享…", action: "share", symbol: "square.and.arrow.up"))

            menu.addItem(.separator())

            // 3. Edit & Path Copy Section
            menu.addItem(makeMenuItem(title: "拷贝", action: "copy", symbol: "doc.on.doc", key: "c", mask: [.command]))
            menu.addItem(makeMenuItem(title: "剪切", action: "cut", symbol: "scissors", key: "x", mask: [.command]))
            if isSingleFolder, let folderURL = singleURL {
                let pasteIntoFolderItem = makeMenuItem(title: "粘贴到「\(folderURL.lastPathComponent)」", action: "pasteIntoSelectedFolder", symbol: "folder.badge.plus")
                pasteIntoFolderItem.isEnabled = clipboardHasFiles
                menu.addItem(pasteIntoFolderItem)

                let moveIntoFolderItem = makeMenuItem(title: "移动剪贴板文件到「\(folderURL.lastPathComponent)」", action: "movePasteIntoSelectedFolder", symbol: "arrow.right.doc.on.clipboard")
                moveIntoFolderItem.isEnabled = clipboardHasFiles
                menu.addItem(moveIntoFolderItem)
            }
            let pasteItem = makeMenuItem(title: "粘贴到当前目录", action: "paste", symbol: "doc.on.clipboard", key: "v", mask: [.command])
            pasteItem.isEnabled = canPaste
            menu.addItem(pasteItem)

            let movePasteItem = makeMenuItem(title: "移动剪贴板文件到此处", action: "movePaste", symbol: "arrow.right.doc.on.clipboard", key: "v", mask: [.command, .option])
            movePasteItem.isEnabled = canPaste
            menu.addItem(movePasteItem)

            let copyPathItem = makeMenuItem(title: "拷贝文件路径", action: "copyPath", symbol: "link", key: "c", mask: [.command, .option])
            menu.addItem(copyPathItem)

            let moreCopyItem = NSMenuItem(title: "更多路径/名称拷贝", action: nil, keyEquivalent: "")
            moreCopyItem.image = NSImage(systemSymbolName: "list.clipboard", accessibilityDescription: nil)
            moreCopyItem.submenu = buildCopyOptionsSubmenu(for: selection)
            menu.addItem(moreCopyItem)

            menu.addItem(makeMenuItem(title: selection.count == 1 ? "重新命名…" : "批量重命名 \(selection.count) 项…", action: "rename", symbol: "pencil", key: "\r", mask: []))
            menu.addItem(makeMenuItem(title: "制作副本", action: "duplicate", symbol: "plus.square.on.square", key: "d", mask: [.command]))

            menu.addItem(.separator())

            // 4. Terminal & Editor Section
            let termItem = makeMenuItem(title: isSingleFolder ? "在「\(selection[0].lastPathComponent)」打开终端" : "在此处打开终端", action: "terminal", symbol: "terminal")
            termItem.submenu = buildPaneTerminalSubmenu(targetDirectory: targetDirectoryForTerminal)
            menu.addItem(termItem)

            let editorTitle = selection.count == 1 ? "用编辑器打开「\(selection[0].lastPathComponent)」" : "用编辑器打开所选项目"
            let editorItem = makeMenuItem(title: editorTitle, action: "editor", symbol: "chevron.left.forwardslash.chevron.right")
            editorItem.submenu = buildPaneEditorSubmenu(targets: targetURLsForEditor)
            menu.addItem(editorItem)

            let revealItem = makeMenuItem(title: "在访达中打开", action: "reveal", symbol: "folder")
            revealItem.submenu = buildFinderAndDefaultAppSubmenu(targets: selection)
            menu.addItem(revealItem)

            menu.addItem(.separator())

            // 5. Archive, Hash, Tags & Stash
            menu.addItem(makeMenuItem(title: "压缩为 ZIP…", action: "zip", symbol: "archivebox"))
            if selection.count == 1 && !isSingleFolder {
                menu.addItem(makeMenuItem(title: "计算 SHA-256 校验和", action: "hash", symbol: "number"))
            }
            menu.addItem(makeMenuItem(title: "自定义标签文本…", action: "tags", symbol: "tag"))
            menu.addItem(makeMenuItem(title: "加入暂存架", action: "stash", symbol: "tray", key: "s", mask: [.command, .shift]))

            menu.addItem(.separator())

            // 6. Info & Trash
            menu.addItem(makeMenuItem(title: "显示简介", action: "info", symbol: "info.circle", key: "i", mask: [.command]))
            let trashItem = makeMenuItem(title: "移到废纸篓…", action: "trash", symbol: "trash", key: "\u{8}", mask: [.command])
            trashItem.attributedTitle = NSAttributedString(string: "移到废纸篓…", attributes: [.foregroundColor: NSColor.systemRed, .font: NSFont.menuFont(ofSize: 0)])
            menu.addItem(trashItem)
        } else {
            // Empty-Area Directory Context Menu
            let newFolder = makeMenuItem(title: "新建文件夹…", action: "newFolder", symbol: "folder.badge.plus", key: "n", mask: [.command, .shift])
            newFolder.isEnabled = contextDirectoryURL != nil
            menu.addItem(newFolder)

            let newFileMenu = NSMenuItem(title: "新建文件", action: #selector(contextAction(_:)), keyEquivalent: "n")
            newFileMenu.keyEquivalentModifierMask = [.command, .option]
            newFileMenu.representedObject = "newFile"
            newFileMenu.target = self
            newFileMenu.image = NSImage(systemSymbolName: "doc.badge.plus", accessibilityDescription: nil)
            newFileMenu.isEnabled = contextDirectoryURL != nil
            newFileMenu.submenu = buildNewFileTemplateSubmenu()
            menu.addItem(newFileMenu)

            let pasteItem = makeMenuItem(title: "粘贴文件到此处", action: "paste", symbol: "doc.on.clipboard", key: "v", mask: [.command])
            pasteItem.isEnabled = canPaste
            menu.addItem(pasteItem)

            let movePasteItem = makeMenuItem(title: "移动剪贴板文件到此处", action: "movePaste", symbol: "arrow.right.doc.on.clipboard", key: "v", mask: [.command, .option])
            movePasteItem.isEnabled = canPaste
            menu.addItem(movePasteItem)

            menu.addItem(.separator())

            let termItem = makeMenuItem(title: "在当前目录打开终端", action: "terminal", symbol: "terminal")
            termItem.submenu = buildPaneTerminalSubmenu(targetDirectory: targetDirectoryForTerminal)
            menu.addItem(termItem)

            let editorItem = makeMenuItem(title: "用编辑器打开当前目录", action: "editor", symbol: "chevron.left.forwardslash.chevron.right")
            editorItem.submenu = buildPaneEditorSubmenu(targets: targetURLsForEditor)
            menu.addItem(editorItem)

            menu.addItem(makeMenuItem(title: "在当前栏新建标签页", action: "newBlankTab", symbol: "plus.square.on.square", key: "t", mask: [.command, .option]))

            menu.addItem(.separator())

            menu.addItem(makeMenuItem(title: "拷贝当前文件夹路径", action: "copyPath", symbol: "doc.on.doc", key: "c", mask: [.command, .option]))
            menu.addItem(makeMenuItem(title: "输入路径跳转…", action: "editPath", symbol: "character.cursor.ibeam", key: "g", mask: [.command, .shift]))

            let revealCurrentItem = makeMenuItem(title: "在访达中打开当前文件夹", action: "revealCurrent", symbol: "folder")
            revealCurrentItem.isEnabled = contextDirectoryURL != nil
            revealCurrentItem.submenu = buildFinderAndDefaultAppSubmenu(targets: contextDirectoryURL.map { [$0] } ?? [])
            menu.addItem(revealCurrentItem)

            menu.addItem(.separator())

            let sortItem = NSMenuItem(title: "排序方式", action: nil, keyEquivalent: "")
            sortItem.image = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: nil)
            sortItem.submenu = buildSortSubmenu()
            menu.addItem(sortItem)

            let viewItem = NSMenuItem(title: "浏览视图", action: nil, keyEquivalent: "")
            viewItem.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
            viewItem.submenu = buildViewModeSubmenu()
            menu.addItem(viewItem)

            let hiddenItem = makeMenuItem(title: hidden ? "隐藏点文件（隐藏文件）" : "显示隐藏文件", action: "toggleHidden", symbol: hidden ? "eye.slash" : "eye", key: ".", mask: [.command, .shift])
            menu.addItem(hiddenItem)

            menu.addItem(makeMenuItem(title: "刷新当前目录", action: "refresh", symbol: "arrow.clockwise", key: "r", mask: [.command, .shift]))
        }
    }

    private func buildFinderAndDefaultAppSubmenu(targets: [URL]) -> NSMenu {
        let sub = NSMenu()
        sub.autoenablesItems = false
        let isPaneFlowDefault = DefaultFolderAppManager.isPaneFlowDefaultForFolders

        let openInFinder = NSMenuItem(title: "在访达 (Finder) 中显示", action: #selector(openDirectlyInFinder(_:)), keyEquivalent: "")
        openInFinder.target = self
        openInFinder.representedObject = targets
        if let finderURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") {
            let icon = NSWorkspace.shared.icon(forFile: finderURL.path)
            icon.size = NSSize(width: 16, height: 16)
            openInFinder.image = icon
        } else {
            openInFinder.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        }
        sub.addItem(openInFinder)

        let openInPaneFlow = NSMenuItem(title: "用本应用 (PaneFlow) 打开", action: #selector(openTargetsInPaneFlow(_:)), keyEquivalent: "")
        openInPaneFlow.target = self
        openInPaneFlow.representedObject = targets
        let selfIcon = NSWorkspace.shared.icon(forFile: Bundle.main.bundleURL.path)
        selfIcon.size = NSSize(width: 16, height: 16)
        openInPaneFlow.image = selfIcon
        sub.addItem(openInPaneFlow)

        sub.addItem(.separator())

        let headerItem = NSMenuItem(title: "默认打开方式设置", action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        sub.addItem(headerItem)

        let setPaneFlowDefault = NSMenuItem(title: "默认用本应用 (PaneFlow) 打开文件夹", action: #selector(setPaneFlowAsDefaultOpener(_:)), keyEquivalent: "")
        setPaneFlowDefault.target = self
        setPaneFlowDefault.state = isPaneFlowDefault ? .on : .off
        setPaneFlowDefault.image = NSImage(systemSymbolName: "checkmark.seal", accessibilityDescription: nil)
        sub.addItem(setPaneFlowDefault)

        let setFinderDefault = NSMenuItem(title: "默认用访达 (Finder) 打开文件夹", action: #selector(setFinderAsDefaultOpener(_:)), keyEquivalent: "")
        setFinderDefault.target = self
        setFinderDefault.state = !isPaneFlowDefault ? .on : .off
        setFinderDefault.image = NSImage(systemSymbolName: "arrow.uturn.backward.circle", accessibilityDescription: nil)
        sub.addItem(setFinderDefault)

        return sub
    }

    @objc private func openDirectlyInFinder(_ sender: NSMenuItem) {
        let targets = (sender.representedObject as? [URL]) ?? (selectedURLs.isEmpty ? contextDirectoryURL.map { [$0] } ?? [] : selectedURLs)
        NSWorkspace.shared.activateFileViewerSelecting(targets)
    }

    @objc private func openTargetsInPaneFlow(_ sender: NSMenuItem) {
        let targets = (sender.representedObject as? [URL]) ?? (selectedURLs.isEmpty ? contextDirectoryURL.map { [$0] } ?? [] : selectedURLs)
        openItems(targets)
    }

    @objc private func setPaneFlowAsDefaultOpener(_ sender: Any?) {
        setDefaultFolderApplication(preferPaneFlow: true)
    }

    @objc private func setFinderAsDefaultOpener(_ sender: Any?) {
        setDefaultFolderApplication(preferPaneFlow: false)
    }

    func setDefaultFolderApplication(preferPaneFlow: Bool) {
        let complete: (Bool) -> Void = { [weak self] succeeded in
            DispatchQueue.main.async {
                guard let self else { return }
                self.reportContextNotice(succeeded
                    ? (preferPaneFlow ? "✓ 已将 PaneFlow 设为默认文件夹打开应用" : "✓ 已恢复使用「访达 (Finder)」作为默认文件夹打开应用")
                    : "未能更改默认文件夹打开应用，请检查系统设置后重试。")
                self.onDirectoryChange?(self.displayedAddressURL)
            }
        }
        if let defaultFolderAppSetter { defaultFolderAppSetter(preferPaneFlow, complete) }
        else if preferPaneFlow { DefaultFolderAppManager.setPaneFlowAsDefaultForFolders(completion: complete) }
        else { DefaultFolderAppManager.restoreFinderAsDefaultForFolders(completion: complete) }
    }

    func handleRevealOrOpenInFinder(targets: [URL]) {
        guard SmokeCheck.output == nil else {
            NSWorkspace.shared.activateFileViewerSelecting(targets)
            return
        }
        if DefaultFolderAppManager.shouldPromptOnRevealInFinder {
            let alert = NSAlert()
            alert.messageText = "在访达中打开"
            alert.informativeText = "您可以选择在系统「访达 (Finder)」中打开，或设置默认使用当前应用（PaneFlow）打开文件夹。"
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "记住我的选择，下次直接打开（可在右键菜单「在访达中打开」子菜单更改）"
            alert.addButton(withTitle: "在访达中打开")
            alert.addButton(withTitle: "默认用本应用 (PaneFlow) 打开")
            alert.addButton(withTitle: "取消")
            let response = alert.runModal()
            if alert.suppressionButton?.state == .on {
                DefaultFolderAppManager.shouldPromptOnRevealInFinder = false
            }
            if response == .alertFirstButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting(targets)
            } else if response == .alertSecondButtonReturn {
                setDefaultFolderApplication(preferPaneFlow: true)
                if let first = targets.first {
                    let isDir = ((try? first.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])).map { $0.isDirectory == true && $0.isPackage != true }) ?? false
                    if isDir && first.standardizedFileURL != currentURL.standardizedFileURL {
                        navigate(first)
                    }
                }
            }
        } else if DefaultFolderAppManager.isPaneFlowDefaultForFolders {
            if let first = targets.first {
                let isDir = ((try? first.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])).map { $0.isDirectory == true && $0.isPackage != true }) ?? false
                if isDir && first.standardizedFileURL != currentURL.standardizedFileURL {
                    navigate(first)
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting(targets)
                }
            }
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(targets)
        }
    }

    private func buildOpenWithSubmenu(for url: URL, allTargets: [URL]) -> NSMenu {
        let sub = NSMenu()
        let isFolder = ((try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])).map { $0.isDirectory == true && $0.isPackage != true }) ?? false
        let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: url)
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: url)
        var ordered: [URL] = []
        if isFolder {
            ordered.append(Bundle.main.bundleURL)
        }
        if let defaultApp, !ordered.contains(where: { $0.standardizedFileURL == defaultApp.standardizedFileURL }) {
            ordered.append(defaultApp)
        }
        for app in apps where !ordered.contains(where: { $0.standardizedFileURL == app.standardizedFileURL }) {
            ordered.append(app)
        }
        for (idx, appURL) in ordered.prefix(12).enumerated() {
            let isSelf = appURL.resolvingSymlinksInPath().standardizedFileURL == Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
            let name = isSelf ? "PaneFlow（本应用）" : FileManager.default.displayName(atPath: appURL.path).replacingOccurrences(of: ".app", with: "")
            let isDefault = (isSelf && isFolder && DefaultFolderAppManager.isPaneFlowDefaultForFolders)
                || (!isSelf && defaultApp?.standardizedFileURL == appURL.standardizedFileURL && !(isFolder && DefaultFolderAppManager.isPaneFlowDefaultForFolders))
            let title = isDefault ? "\(name)（默认）" : name
            let item = NSMenuItem(title: title, action: #selector(openWithSpecificApp(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = (appURL, allTargets)
            item.state = isDefault ? .on : .off
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            sub.addItem(item)
            if idx == 0 && ordered.count > 1 { sub.addItem(.separator()) }
        }
        if !ordered.isEmpty { sub.addItem(.separator()) }
        if isFolder {
            let setDefaultItem = NSMenuItem(title: "设为默认用 PaneFlow 打开文件夹", action: #selector(setPaneFlowAsDefaultOpener(_:)), keyEquivalent: "")
            setDefaultItem.target = self
            setDefaultItem.state = DefaultFolderAppManager.isPaneFlowDefaultForFolders ? .on : .off
            setDefaultItem.image = NSImage(systemSymbolName: "checkmark.seal", accessibilityDescription: nil)
            sub.addItem(setDefaultItem)
        }
        let other = makeMenuItem(title: "选择其他应用程序…", action: "openWith", symbol: "ellipsis.circle")
        sub.addItem(other)
        return sub
    }

    @objc private func openWithSpecificApp(_ sender: NSMenuItem) {
        guard let (appURL, targets) = sender.representedObject as? (URL, [URL]) else { return }
        NSWorkspace.shared.open(targets, withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
    }

    private func buildCopyOptionsSubmenu(for urls: [URL]) -> NSMenu {
        let sub = NSMenu()
        let posix = NSMenuItem(title: "拷贝完整路径 (POSIX)", action: #selector(copyPathsPOSIX(_:)), keyEquivalent: "")
        posix.target = self; posix.representedObject = urls; posix.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        sub.addItem(posix)

        let names = NSMenuItem(title: "仅拷贝文件名", action: #selector(copyFileNames(_:)), keyEquivalent: "")
        names.target = self; names.representedObject = urls; names.image = NSImage(systemSymbolName: "textformat", accessibilityDescription: nil)
        sub.addItem(names)

        let escaped = NSMenuItem(title: "拷贝终端转义路径", action: #selector(copyPathsEscaped(_:)), keyEquivalent: "")
        escaped.target = self; escaped.representedObject = urls; escaped.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
        sub.addItem(escaped)

        let fileURLs = NSMenuItem(title: "拷贝 file:// URL", action: #selector(copyPathsFileURL(_:)), keyEquivalent: "")
        fileURLs.target = self; fileURLs.representedObject = urls; fileURLs.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        sub.addItem(fileURLs)
        return sub
    }

    @objc private func copyPathsPOSIX(_ sender: NSMenuItem) {
        guard let urls = sender.representedObject as? [URL] else { return }
        let text = urls.map(\.path).joined(separator: "\n")
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        status.stringValue = "✓ 已拷贝 \(urls.count) 个完整路径"
    }
    @objc private func copyFileNames(_ sender: NSMenuItem) {
        guard let urls = sender.representedObject as? [URL] else { return }
        let text = urls.map(\.lastPathComponent).joined(separator: "\n")
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        status.stringValue = "✓ 已拷贝 \(urls.count) 个文件名"
    }
    @objc private func copyPathsEscaped(_ sender: NSMenuItem) {
        guard let urls = sender.representedObject as? [URL] else { return }
        let text = urls.map { Self.shellEscaped($0.path) }.joined(separator: " ")
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        status.stringValue = "✓ 已拷贝终端转义路径"
    }
    @objc private func copyPathsFileURL(_ sender: NSMenuItem) {
        guard let urls = sender.representedObject as? [URL] else { return }
        let text = urls.map(\.absoluteString).joined(separator: "\n")
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        status.stringValue = "✓ 已拷贝 file:// URL"
    }

    private func buildNewFileTemplateSubmenu() -> NSMenu {
        let sub = NSMenu()
        let templates: [(String, String, String, String)] = [
            ("纯文本文件 (.txt)", "新建文本.txt", "", "doc.text"),
            ("Markdown 文档 (.md)", "未命名笔记.md", "# 未命名笔记\n\n", "doc.richtext"),
            ("JSON 配置 (.json)", "config.json", "{\n  \n}\n", "curlybraces"),
            ("Shell 脚本 (.sh)", "script.sh", "#!/bin/zsh\nset -euo pipefail\n\n", "terminal"),
            ("Python 脚本 (.py)", "main.py", "#!/usr/bin/env python3\n# -*- coding: utf-8 -*-\n\n", "chevron.left.forwardslash.chevron.right")
        ]
        for (title, filename, content, symbol) in templates {
            let item = NSMenuItem(title: title, action: #selector(createTemplateFile(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = (filename, content)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            sub.addItem(item)
        }
        sub.addItem(.separator())
        sub.addItem(makeMenuItem(title: "自定义文件名…", action: "newFile", symbol: "doc.badge.plus", key: "n", mask: [.command, .option]))
        return sub
    }

    @objc private func createTemplateFile(_ sender: NSMenuItem) {
        guard let (defaultName, content) = sender.representedObject as? (String, String) else { return }
        guard let directory = requireContextDirectory() else { return }
        let ext = (defaultName as NSString).pathExtension
        let base = (defaultName as NSString).deletingPathExtension
        var candidate = directory.appendingPathComponent(defaultName)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) && index < 1000 {
            let nextName = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            candidate = directory.appendingPathComponent(nextName)
            index += 1
        }
        do {
            try Data(content.utf8).write(to: candidate, options: .withoutOverwriting)
            if selectedTag == nil { pendingSelectURL = candidate.standardizedFileURL }
            refresh()
            reportContextNotice("✓ 已创建：\(candidate.path)" + (selectedTag != nil ? "（当前标签列表仅显示已标记项目）" : ""))
        } catch {
            let a = NSAlert(); a.messageText = "无法创建文件"; a.informativeText = error.localizedDescription; a.runModal()
        }
    }

    private func buildPaneTerminalSubmenu(targetDirectory: URL) -> NSMenu {
        let sub = NSMenu()
        let terminals = ExternalAppDetector.installedTerminals()
        let preferred = ExternalAppDetector.preferredTerminal
        for app in terminals {
            let isDefault = app.url.standardizedFileURL == preferred?.url.standardizedFileURL
            let item = NSMenuItem(title: isDefault ? "\(app.name)（默认）" : app.name, action: #selector(openTerminalWithApp(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = (app, targetDirectory)
            item.state = isDefault ? .on : .off
            let icon = NSWorkspace.shared.icon(forFile: app.url.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            sub.addItem(item)
        }
        return sub
    }

    @objc private func openTerminalWithApp(_ sender: NSMenuItem) {
        guard let (app, dir) = sender.representedObject as? (ExternalAppInfo, URL) else { return }
        ExternalAppDetector.preferredTerminal = app
        NSWorkspace.shared.open([dir], withApplicationAt: app.url, configuration: NSWorkspace.OpenConfiguration())
        status.stringValue = "✓ 已使用 \(app.name) 打开 \(dir.lastPathComponent)"
    }

    private func buildPaneEditorSubmenu(targets: [URL]) -> NSMenu {
        let sub = NSMenu()
        let editors = ExternalAppDetector.installedEditors()
        let preferred = ExternalAppDetector.preferredEditor
        for app in editors {
            let isDefault = app.url.standardizedFileURL == preferred?.url.standardizedFileURL
            let item = NSMenuItem(title: isDefault ? "\(app.name)（默认）" : app.name, action: #selector(openEditorWithApp(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = (app, targets)
            item.state = isDefault ? .on : .off
            let icon = NSWorkspace.shared.icon(forFile: app.url.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            sub.addItem(item)
        }
        if !editors.isEmpty { sub.addItem(.separator()) }
        let custom = makeMenuItem(title: "选择其他编辑器应用…", action: "editorChoose", symbol: "ellipsis.circle")
        sub.addItem(custom)
        return sub
    }

    @objc private func openEditorWithApp(_ sender: NSMenuItem) {
        guard let (app, targets) = sender.representedObject as? (ExternalAppInfo, [URL]) else { return }
        ExternalAppDetector.preferredEditor = app
        NSWorkspace.shared.open(targets, withApplicationAt: app.url, configuration: NSWorkspace.OpenConfiguration())
        status.stringValue = "✓ 已使用 \(app.name) 打开"
    }

    private func buildSortSubmenu() -> NSMenu {
        let sub = NSMenu()
        for (s, title) in [(FileSort.name, "按名称"), (.modified, "按修改时间"), (.size, "按大小"), (.kind, "按种类")] {
            let item = NSMenuItem(title: title, action: #selector(sortByMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = s.rawValue
            item.state = (sort == s) ? .on : .off
            sub.addItem(item)
        }
        sub.addItem(.separator())
        let ascItem = NSMenuItem(title: "升序排列", action: #selector(setSortAscending), keyEquivalent: "")
        ascItem.target = self; ascItem.state = ascending ? .on : .off
        sub.addItem(ascItem)
        let descItem = NSMenuItem(title: "降序排列", action: #selector(setSortDescending), keyEquivalent: "")
        descItem.target = self; descItem.state = !ascending ? .on : .off
        sub.addItem(descItem)
        return sub
    }

    @objc private func sortByMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let newSort = FileSort(rawValue: raw) else { return }
        sort = newSort; saveCurrentTab(); onTabsChanged?(); refresh()
    }
    @objc private func setSortAscending() { ascending = true; saveCurrentTab(); onTabsChanged?(); refresh() }
    @objc private func setSortDescending() { ascending = false; saveCurrentTab(); onTabsChanged?(); refresh() }

    private func buildViewModeSubmenu() -> NSMenu {
        let sub = NSMenu()
        let modes = [("列表视图", "list.bullet", 0), ("图标视图", "square.grid.2x2", 1), ("分栏视图", "rectangle.split.3x1", 2), ("画廊视图", "rectangle.bottomthird.inset.filled", 3)]
        for (title, sym, idx) in modes {
            let item = NSMenuItem(title: title, action: #selector(viewModeFromMenu(_:)), keyEquivalent: "")
            item.target = self; item.tag = idx
            item.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            item.state = (mode == idx) ? .on : .off
            sub.addItem(item)
        }
        return sub
    }
    @objc private func viewModeFromMenu(_ sender: NSMenuItem) {
        setViewMode(sender.tag)
        onDirectoryChange?(currentURL)
    }

    private func toggleQuickTag(_ tagName: String, for urls: [URL]) {
        guard !urls.isEmpty else { return }
        let reads = urls.map { url in Result { try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? [] } }
        let remove = reads.allSatisfy { (try? $0.get().contains(tagName)) == true }
        performTagMutation(urls) { index in
            var current = try reads[index].get()
            if remove { current.removeAll { $0 == tagName } }
            else if !current.contains(tagName) { current.append(tagName) }
            return current
        }
        if (lastTagMutationReport?.succeeded ?? 0) > 0 { onTagsDiscovered?([tagName]) }
    }

    private func clearQuickTags(for urls: [URL]) {
        performTagMutation(urls) { _ in [] }
    }

    private func performTagMutation(_ urls: [URL], values: (Int) throws -> [String]) {
        guard !urls.isEmpty else { return }
        var report = TagMutationReport(attempted: urls.count)
        for (index, url) in urls.enumerated() {
            do { try TagColorHelper.applyTagsWithFinderColors(try values(index), to: url); report.succeeded += 1 }
            catch { report.failures.append(url.lastPathComponent + "：" + error.localizedDescription) }
        }
        lastTagMutationReport = report
        refresh()
        let summary = report.failures.isEmpty
            ? "✓ 标签已更新：\(report.succeeded)/\(report.attempted) 项"
            : "标签更新未全部完成：\(report.succeeded)/\(report.attempted) 项成功，\(report.failures.count) 项失败。\(report.failures.joined(separator: "；"))"
        reportContextNotice(summary)
    }

    @objc private func contextAction(_ sender: NSMenuItem) {
        onActivate?(self)
        guard let action = sender.representedObject as? String else { return }
        switch action {
        case "open": openSelection()
        case "quickLook": quickLook()
        case "share":
            let picker = NSSharingServicePicker(items: selectedURLs)
            picker.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
        case "newBlankTab": newTab()
        case "editPath": focusPath()
        case "reveal":
            if !selectedURLs.isEmpty { handleRevealOrOpenInFinder(targets: selectedURLs) }
            else if let directory = requireContextDirectory() { handleRevealOrOpenInFinder(targets: [directory]) }
        case "revealCurrent":
            if let directory = requireContextDirectory() { handleRevealOrOpenInFinder(targets: [directory]) }
        case "toggleHidden": toggleHidden()
        case "refresh": refresh()
        default: onAction?(action, self)
        }
    }

    private func handleKey(_ e: NSEvent) -> Bool {
        onActivate?(self)
        if e.keyCode == 49 && e.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty { quickLook(); return true }
        if e.keyCode == 36 { onAction?("rename", self); return true }
        if e.modifierFlags.contains(.command) {
            switch e.keyCode {
            case 126: goUp(); return true
            case 125: openSelection(); return true
            case 51: onAction?("trash", self); return true
            default: break
            }
        }
        return false
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard visible.indices.contains(row), let col = tableColumn else { return nil }
        let item = visible[row]
        let identifier = col.identifier
        let cell: NSTableCellView
        if let reused = table.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView { cell = reused }
        else {
            cell = NSTableCellView(); cell.identifier = identifier
            let label = NSTextField(labelWithString: ""); label.font = .systemFont(ofSize: 13); label.lineBreakMode = .byTruncatingMiddle
            label.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(label); cell.textField = label
            let leading: CGFloat = identifier.rawValue == "name" ? 24 : 0
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: leading),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -3),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            if identifier.rawValue == "name" {
                let icon = NSImageView(); icon.imageScaling = .scaleProportionallyUpOrDown
                icon.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(icon); cell.imageView = icon
                NSLayoutConstraint.activate([
                    icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    icon.widthAnchor.constraint(equalToConstant: 18),
                    icon.heightAnchor.constraint(equalToConstant: 18)
                ])
            }
        }
        cell.textField?.textColor = identifier.rawValue == "name" ? .labelColor : .secondaryLabelColor
        switch identifier.rawValue {
        case "name":
            cell.textField?.stringValue = item.name
            cell.imageView?.identifier = NSUserInterfaceItemIdentifier(item.url.path)
            if AppIconCache.isApplicationBundle(item.url) {
                cell.imageView?.contentTintColor = nil
                cell.imageView?.image = AppIconCache.shared.iconImmediate(for: item.url)
            } else if let cached = AppIconCache.shared.cachedIcon(for: item.url) {
                cell.imageView?.contentTintColor = nil
                cell.imageView?.image = cached
            } else {
                cell.imageView?.image = NSImage(systemSymbolName: item.isDirectory ? (item.isPackage ? "shippingbox.fill" : "folder.fill") : (item.isSymbolicLink ? "link" : "doc"), accessibilityDescription: nil)
                cell.imageView?.contentTintColor = item.isDirectory ? .systemBlue : .secondaryLabelColor
                AppIconCache.shared.request(item.url) { [weak cell] image in
                    guard cell?.imageView?.identifier?.rawValue == item.url.path else { return }
                    cell?.imageView?.contentTintColor = nil
                    cell?.imageView?.image = image
                }
            }
        case "size":
            cell.textField?.stringValue = item.isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)
        case "modified":
            cell.textField?.stringValue = item.modified.map(Self.dateFormatter.string(from:)) ?? "—"
        case "kind":
            let isApp = AppIconCache.isApplicationBundle(item.url)
            cell.textField?.stringValue = isApp ? "应用程序" : (item.isDirectory ? (item.isPackage ? "程序包" : "文件夹") : (item.url.pathExtension.isEmpty ? "文件" : item.url.pathExtension.uppercased()))
        case "tags":
            if item.tags.isEmpty {
                cell.textField?.stringValue = ""
            } else {
                cell.textField?.attributedStringValue = TagColorHelper.attributedTags(item.tags)
            }
        default: break
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !updatingSortIndicator else { return }
        guard let descriptor = tableView.sortDescriptors.first, let key = descriptor.key, let sort = FileSort(rawValue: key) else { return }
        self.sort = sort; ascending = descriptor.ascending; saveCurrentTab(); onTabsChanged?(); refresh()
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !restoringSelection else { return }
        selectionRevision += 1
        pendingRestoredSelection = nil
        pendingSelectURL = nil
        updateAddressFieldForCurrentContext()
        updateGallery()
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { previewURLs = selectedURLs; QLPreviewPanel.shared().reloadData() }
    }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? { visible.indices.contains(row) ? visible[row].url as NSURL : nil }
    private func dropFolder(row: Int, operation op: NSTableView.DropOperation) -> URL? {
        // Tag results mix folders, so dropping on blank space only targets a real directory listing.
        if op == .on, visible.indices.contains(row), visible[row].isDirectory, !visible[row].isPackage { return visible[row].url }
        return selectedTag == nil ? currentURL : nil
    }
    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
        guard let target = dropFolder(row: row, operation: op) else { return [] }
        if target == currentURL { tableView.setDropRow(-1, dropOperation: .on) }
        return DropPolicy.operation(info, destination: target)
    }
    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
        let urls = DropPolicy.fileURLs(info)
        guard !urls.isEmpty, let target = dropFolder(row: row, operation: op), let onDropURLs else { return false }
        let operation = DropPolicy.operation(info, destination: target)
        guard !operation.isEmpty else { return false }
        onActivate?(self)
        onDropURLs(urls, target, operation == .move); return true
    }
    func quickLook() {
        previewURLs = selectedURLs; guard !previewURLs.isEmpty else { return }
        let panel = QLPreviewPanel.shared()!
        panel.dataSource = self; panel.delegate = self; panel.reloadData(); panel.makeKeyAndOrderFront(nil)
    }
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self; panel.delegate = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil; panel.delegate = nil }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewURLs.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { previewURLs.indices.contains(index) ? previewURLs[index] as NSURL : nil }

    private func display(_ child: NSView) {
        for subview in displayHost.subviews { subview.removeFromSuperview() }
        child.translatesAutoresizingMaskIntoConstraints = false; displayHost.addSubview(child)
        NSLayoutConstraint.activate([child.leadingAnchor.constraint(equalTo: displayHost.leadingAnchor), child.trailingAnchor.constraint(equalTo: displayHost.trailingAnchor), child.topAnchor.constraint(equalTo: displayHost.topAnchor), child.bottomAnchor.constraint(equalTo: displayHost.bottomAnchor)])
    }
    @objc private func modeChanged() {
        let selection = pendingRestoredSelection ?? Set(selectedURLs.map(FileSelection.key))
        let old = mode; mode = modePicker.indexOfSelectedItem; saveCurrentTab(); onTabsChanged?(); onActivate?(self)
        pendingRestoredSelection = selection
        if old == 2 && mode != 2 { columns.close() }
        previewHost.isHidden = mode != 3; if mode != 3 { discardGalleryPreview() }
        display(mode == 1 ? iconScroll : mode == 2 ? columns : tableScroll)
        if old == 2 || mode == 2 { refresh() }
        else {
            reloadViews(preserving: selection)
            pendingRestoredSelection = nil
            updateAddressFieldForCurrentContext()
        }
    }
    var diagnosticEntryCount: Int { mode == 2 ? columns.diagnosticEntryCount : visible.count }
    var diagnosticURLs: [URL] { mode == 2 ? columns.diagnosticURLs : visible.map(\.url) }
    /// Drop targets for the smoke test, which feeds them synthetic NSDraggingInfo objects.
    var diagnosticTable: NSTableView { table }
    var diagnosticIcons: NSCollectionView { icons }
    var diagnosticColumnTable: NSTableView? { columns.diagnosticLastTable }
    var diagnosticTabButtons: [PaneTabButton] { tabBar.arrangedSubviews.compactMap { $0 as? PaneTabButton } }
    func diagnosticSelect(_ urls: [URL]) {
        let wanted = Set(urls.map(DropPolicy.canonical))
        let rows = IndexSet(visible.indices.filter { wanted.contains(DropPolicy.canonical(visible[$0].url)) })
        table.selectRowIndexes(rows, byExtendingSelection: false)
        icons.selectionIndexPaths = Set(rows.map { IndexPath(item: $0, section: 0) })
        updateAddressFieldForCurrentContext()
    }
    func diagnosticRow(of url: URL) -> Int? { visible.firstIndex { DropPolicy.canonical($0.url) == DropPolicy.canonical(url) } }
    func diagnosticImage(for url: URL) -> NSImage? {
        let target = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard let row = visible.firstIndex(where: { $0.url.resolvingSymlinksInPath().standardizedFileURL.path == target }) else { return nil }
        table.layoutSubtreeIfNeeded()
        guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView else { return nil }
        return cell.imageView?.image
    }
    func setDiagnosticView(_ value: Int) { modePicker.selectItem(at: value); modeChanged() }
    private func restoreVisibleSelection(_ selection: Set<URL>) {
        let wasRestoring = restoringSelection
        restoringSelection = true
        defer { restoringSelection = wasRestoring }
        let rows = IndexSet(visible.indices.filter { selection.contains(FileSelection.key(visible[$0].url)) })
        table.selectRowIndexes(rows, byExtendingSelection: false)
        icons.selectionIndexPaths = Set(rows.map { IndexPath(item: $0, section: 0) })
    }
    private func updateSortIndicator() {
        updatingSortIndicator = true
        table.sortDescriptors = [NSSortDescriptor(key: sort.rawValue, ascending: ascending)]
        updatingSortIndicator = false
    }
    private func reloadViews(preserving selection: Set<URL>? = nil) {
        let wanted = selection ?? Set(selectedURLs.map(FileSelection.key))
        restoringSelection = true
        table.reloadData(); icons.reloadData()
        restoreVisibleSelection(wanted)
        restoringSelection = false
        updateGallery()
    }
    private func discardGalleryPreview() {
        guard let oldPreview = preview else { return }
        preview = nil
        if !oldPreview.isClosed { oldPreview.previewItem = nil }
        oldPreview.close()
        oldPreview.removeFromSuperview()
    }
    private func updateGallery() {
        guard mode == 3, previewHost.window != nil else { return }
        guard preview?.isClosed != true else { return }
        if preview == nil, let view = GalleryPreviewView(frame: .zero, style: .normal) {
            view.shouldCloseWithWindow = false; view.translatesAutoresizingMaskIntoConstraints = false; previewHost.addSubview(view)
            NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: previewHost.leadingAnchor), view.trailingAnchor.constraint(equalTo: previewHost.trailingAnchor), view.topAnchor.constraint(equalTo: previewHost.topAnchor), view.bottomAnchor.constraint(equalTo: previewHost.bottomAnchor)])
            preview = view
        }
        preview?.previewItem = selectedURLs.first.map { $0 as NSURL }
    }
    func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { visible.count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: NSUserInterfaceItemIdentifier("file"), for: indexPath) as! FileIconItem
        item.configure(visible[indexPath.item]); return item
    }
    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard !restoringSelection else { return }
        selectionRevision += 1
        pendingRestoredSelection = nil
        pendingSelectURL = nil
        onActivate?(self)
        updateAddressFieldForCurrentContext()
    }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        guard !restoringSelection else { return }
        selectionRevision += 1
        pendingRestoredSelection = nil
        pendingSelectURL = nil
        updateAddressFieldForCurrentContext()
    }
    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? { visible.indices.contains(indexPath.item) ? visible[indexPath.item].url as NSURL : nil }
    func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool { true }
}

final class FileTable: NSTableView {
    var onActivate: (() -> Void)?
    var onKey: ((NSEvent) -> Bool)?
    override func mouseDown(with event: NSEvent) { onActivate?(); super.mouseDown(with: event) }
    override func becomeFirstResponder() -> Bool { onActivate?(); return super.becomeFirstResponder() }
    override func keyDown(with event: NSEvent) { if onKey?(event) != true { super.keyDown(with: event) } }
    override func menu(for event: NSEvent) -> NSMenu? {
        onActivate?()
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 && !selectedRowIndexes.contains(row) { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        if row < 0 { deselectAll(nil) }
        return super.menu(for: event)
    }
}

extension BrowserPane {
    func stopTagSearch() {
        tagResultTask?.cancel(); tagResultTask = nil
        tagQuery?.stop(); tagQuery = nil; selectedTag = nil
        tagObservers.forEach { NotificationCenter.default.removeObserver($0) }; tagObservers.removeAll()
    }
    func showTag(_ tag: String) {
        guard !tag.isEmpty else { return }
        let changingTag = selectedTag != tag
        stopTagSearch()
        if changingTag {
            pendingRestoredSelection = []
            // A row selected in the previous directory must not select an unrelated tag result.
            table.deselectAll(nil)
            icons.selectionIndexPaths = []
        }
        var map: [String: FileEntry] = [:]
        var subdirsToScan: [URL] = []
        let enumOptions: FileManager.DirectoryEnumerationOptions = hidden ? [] : [.skipsHiddenFiles]
        if let dirURLs = try? FileManager.default.contentsOfDirectory(at: currentURL, includingPropertiesForKeys: Array(FileEntry.resourceKeys), options: enumOptions) {
            for u in dirURLs {
                let candidateURL = currentURL.appendingPathComponent(u.lastPathComponent)
                let key = candidateURL.resolvingSymlinksInPath().standardizedFileURL.path
                if let e = try? FileEntry.read(candidateURL) {
                    TagColorHelper.recordTaggedURL(candidateURL, tags: e.tags)
                    if e.tags.contains(tag), TagResultVisibility.includes(candidateURL, showHidden: hidden, relativeTo: currentURL) {
                        TagColorHelper.harvestFinderTags(from: candidateURL)
                        map[key] = e
                    }
                    if e.isDirectory && !e.isPackage && !e.isSymbolicLink {
                        subdirsToScan.append(candidateURL)
                    }
                }
            }
        }
        for knownURL in TagColorHelper.knownURLs(for: tag) {
            let key = knownURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard map[key] == nil else { continue }
            if let e = try? FileEntry.read(knownURL) {
                TagColorHelper.recordTaggedURL(knownURL, tags: e.tags)
                if e.tags.contains(tag), TagResultVisibility.includes(knownURL, showHidden: hidden, relativeTo: currentURL) {
                    map[key] = e
                }
            } else {
                TagColorHelper.recordTaggedURL(knownURL, tags: [])
            }
        }
        let localEntries = DirectoryScanner.sorted(Array(map.values), by: sort, ascending: ascending)
        if mode == 2 { modePicker.selectItem(at: 0); modeChanged() }
        scanTask?.cancel(); filterTask?.cancel(); watcher?.cancel(); watcher = nil
        selectedTag = tag; tagResultsReceived = false
        let token = UUID(); generation = token
        let baseURL = currentURL
        let showHiddenFiles = hidden
        entries = localEntries; applyFilter(); spinner.startAnimation(nil)
        heading.stringValue = "标签：\(tag)"
        updateAddressFieldForCurrentContext()
        status.stringValue = localEntries.isEmpty
            ? "正在搜索「\(tag)」标签文件与文件夹…"
            : "已找到 \(localEntries.count) 项 · 正在同步 Spotlight 索引…"
        folderImage.contentTintColor = nil
        folderImage.image = TagColorHelper.dotImage(for: tag, diameter: 14)
        saveCurrentTab(); rebuildTabs(); onTabsChanged?()
        let tagSort = sort, tagAscending = ascending
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryLocalComputerScope]
        let escapedTag = tag.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        query.predicate = NSPredicate(fromMetadataQueryString: "kMDItemUserTags == \"\(escapedTag)\"cdw || kMDItemUserTags == '*'")
            ?? NSPredicate(format: "ANY %K == %@", "kMDItemUserTags", tag)
        tagQuery = query
        let runCandidateMerge: ([URL]) -> Void = { [weak self] spotlightURLs in
            guard let self, self.generation == token, self.selectedTag == tag else { return }
            self.tagResultTask?.cancel()
            self.tagResultTask = Task { [weak self] in
                let worker = Task.detached(priority: .utility) { () -> [FileEntry] in
                    let baseResolved = baseURL.resolvingSymlinksInPath().standardizedFileURL.path
                    let baseOriginal = baseURL.standardizedFileURL.path
                    var subdirCandidates: [URL] = []
                    let opts: FileManager.DirectoryEnumerationOptions = showHiddenFiles ? [] : [.skipsHiddenFiles]
                    for sub in subdirsToScan.prefix(60) {
                        if Task.isCancelled { break }
                        if let children = try? FileManager.default.contentsOfDirectory(at: sub, includingPropertiesForKeys: Array(FileEntry.resourceKeys), options: opts) {
                            for child in children {
                                subdirCandidates.append(sub.appendingPathComponent(child.lastPathComponent))
                            }
                        }
                    }
                    var found: [String: FileEntry] = [:]
                    var seen = Set<String>()
                    let candidates = localEntries.map(\.url) + TagColorHelper.knownURLs(for: tag) + subdirCandidates + spotlightURLs
                    // Spotlight can lag behind tag edits. Validate every candidate against the current file metadata.
                    for url in candidates {
                        if Task.isCancelled { break }
                        let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
                        if seen.insert(resolvedPath).inserted {
                            var targetURL = url
                            if resolvedPath.hasPrefix(baseResolved + "/"), baseResolved != baseOriginal {
                                let suffix = String(resolvedPath.dropFirst(baseResolved.count + 1))
                                targetURL = baseURL.appendingPathComponent(suffix)
                            }
                            let freshURL = URL(fileURLWithPath: targetURL.path)
                            if let entry = try? FileEntry.read(freshURL) {
                                TagColorHelper.recordTaggedURL(freshURL, tags: entry.tags)
                                if entry.tags.contains(tag), TagResultVisibility.includes(freshURL, showHidden: showHiddenFiles, relativeTo: baseURL) {
                                    TagColorHelper.harvestFinderTags(from: targetURL)
                                    found[resolvedPath] = entry
                                }
                            } else {
                                TagColorHelper.recordTaggedURL(freshURL, tags: [])
                            }
                        }
                    }
                    return DirectoryScanner.sorted(Array(found.values), by: tagSort, ascending: tagAscending)
                }
                let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
                guard let self, !Task.isCancelled, self.generation == token, self.selectedTag == tag else { return }
                self.tagResultsReceived = true; self.entries = result; self.applyFilter(); self.heading.stringValue = "标签：\(tag)"
                self.status.stringValue = "标签「\(tag)」共 \(result.count) 项"; self.spinner.stopAnimation(nil)
            }
        }
        runCandidateMerge([])
        let update: (Notification) -> Void = { [weak self, weak query] _ in
            guard let self, let query, self.tagQuery === query, self.generation == token else { return }
            query.disableUpdates()
            let urls = query.results.compactMap { item -> URL? in
                guard let md = item as? NSMetadataItem else { return nil }
                if let path = md.value(forAttribute: NSMetadataItemPathKey) as? String {
                    return URL(fileURLWithPath: path)
                }
                return md.value(forAttribute: NSMetadataItemURLKey) as? URL
            }
            query.enableUpdates()
            runCandidateMerge(urls)
        }
        tagObservers = [.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate].map {
            NotificationCenter.default.addObserver(forName: $0, object: query, queue: .main, using: update)
        }
        if !query.start() { tagQuery = nil; spinner.stopAnimation(nil); status.stringValue = "标签「\(tag)」共 \(localEntries.count) 项" }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.generation == token, self.selectedTag == tag, !self.tagResultsReceived else { return }
            self.spinner.stopAnimation(nil)
            self.status.stringValue = "标签「\(tag)」共 \(self.entries.count) 项"
        }
    }
}

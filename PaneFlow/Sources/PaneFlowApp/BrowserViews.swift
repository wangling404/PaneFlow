import AppKit
import PaneFlowCore

enum FileSelection {
    static func key(_ url: URL) -> URL {
        if url.path == "/" { return url.standardizedFileURL }
        // Resolve the containing directory, not a symbolic-link item itself.
        return url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent).standardizedFileURL
    }
}

enum FileOpenGesture {
    static func requestsNewTab(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .leftMouseDown || event.type == .leftMouseUp else { return false }
        return event.modifierFlags.contains(.command) && event.clickCount == 2
    }
}

/// Finder-compatible drag & drop decisions shared by list, icon, column and sidebar drop targets.
/// ⌥ forces copy, ⌘ forces move; otherwise items move on the same volume and copy across volumes.
enum DropPolicy {
    static func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    static func canonical(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }

    static func isSameFolder(_ source: URL, _ directory: URL) -> Bool {
        canonical(source.deletingLastPathComponent()) == canonical(directory)
    }

    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        guard let left = (try? a.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject,
              let right = (try? b.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject else { return false }
        return left.isEqual(right)
    }

    /// Returns `.move`, `.copy` or `[]` (drop rejected / no-op).
    static func operation(urls: [URL], destination: URL, allowed: NSDragOperation,
                          flags: NSEvent.ModifierFlags = NSEvent.modifierFlags) -> NSDragOperation {
        guard !urls.isEmpty else { return [] }
        let target = canonical(destination).path
        // A folder can never be dropped into itself or one of its descendants.
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            let source = canonical(url).path
            if target == source || target.hasPrefix(source.hasSuffix("/") ? source : source + "/") { return [] }
        }
        let canMove = allowed.contains(.move) || allowed.contains(.generic)
        let canCopy = allowed.contains(.copy)
        var move: Bool
        if flags.contains(.option) { move = false }
        else if flags.contains(.command) { move = true }
        else { move = urls.allSatisfy { sameVolume($0, destination) } }
        if move && !canMove { move = false }
        if !move && !canCopy { if canMove { move = true } else { return [] } }
        // Moving items onto the folder that already contains them does nothing (like Finder).
        if move && urls.allSatisfy({ isSameFolder($0, destination) }) { return [] }
        return move ? .move : .copy
    }

    static func operation(_ info: NSDraggingInfo, destination: URL) -> NSDragOperation {
        operation(urls: fileURLs(info), destination: destination, allowed: info.draggingSourceOperationMask)
    }
}

final class FileIconItem: NSCollectionViewItem {
    override func loadView() {
        view = NSView(); view.wantsLayer = true; view.layer?.cornerRadius = 7
        let image = NSImageView(); image.imageScaling = .scaleProportionallyUpOrDown
        let label = NSTextField(labelWithString: ""); label.font = .systemFont(ofSize: 11); label.alignment = .center; label.maximumNumberOfLines = 2; label.lineBreakMode = .byTruncatingMiddle
        for child in [image, label] { child.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(child) }
        imageView = image; textField = label
        NSLayoutConstraint.activate([
            image.topAnchor.constraint(equalTo: view.topAnchor, constant: 7),
            image.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            image.widthAnchor.constraint(equalToConstant: 46),
            image.heightAnchor.constraint(equalToConstant: 46),
            label.topAnchor.constraint(equalTo: image.bottomAnchor, constant: 5),
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            label.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -4)
        ])
    }
    override var isSelected: Bool {
        didSet {
            view.layer?.backgroundColor = (isSelected ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.28) : NSColor.clear).cgColor
        }
    }
    func configure(_ entry: FileEntry) {
        _ = view
        if entry.tags.isEmpty {
            textField?.stringValue = entry.name
        } else {
            let attr = NSMutableAttributedString()
            for tag in entry.tags.prefix(3) {
                attr.append(NSAttributedString(string: "●", attributes: [.foregroundColor: TagColorHelper.color(for: tag), .font: NSFont.systemFont(ofSize: 9)]))
            }
            attr.append(NSAttributedString(string: " " + entry.name, attributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 11)]))
            textField?.attributedStringValue = attr
        }
        view.toolTip = entry.tags.isEmpty ? entry.name : "\(entry.name)\n标签：\(entry.tags.joined(separator: "、"))"
        imageView?.identifier = NSUserInterfaceItemIdentifier(entry.url.path)
        if let cached = AppIconCache.shared.cachedIcon(for: entry.url) {
            imageView?.contentTintColor = nil
            imageView?.image = cached
        } else {
            imageView?.image = NSImage(systemSymbolName: entry.isDirectory ? (entry.isPackage ? "shippingbox.fill" : "folder.fill") : (entry.isSymbolicLink ? "link" : "doc.fill"), accessibilityDescription: nil)
            imageView?.contentTintColor = entry.isDirectory ? .systemBlue : .secondaryLabelColor
            AppIconCache.shared.request(entry.url) { [weak self] icon in
                guard self?.imageView?.identifier?.rawValue == entry.url.path else { return }
                self?.imageView?.contentTintColor = nil
                self?.imageView?.image = icon
            }
        }
    }
}

final class FileIconCollection: NSCollectionView {
    var onActivate: (() -> Void)?
    var onKey: ((NSEvent) -> Bool)?
    var onOpen: (() -> Void)?
    var onOpenInNewTab: (() -> Void)?
    var onDrop: (([URL], NSPoint, Bool) -> Void)?
    override func mouseDown(with event: NSEvent) {
        onActivate?()
        super.mouseDown(with: event)
        if event.clickCount == 2 {
            if event.modifierFlags.contains(.command), let onOpenInNewTab {
                onOpenInNewTab()
            } else {
                onOpen?()
            }
        }
    }
    override func becomeFirstResponder() -> Bool { onActivate?(); return super.becomeFirstResponder() }
    override func keyDown(with event: NSEvent) { if onKey?(event) != true { super.keyDown(with: event) } }
    override func menu(for event: NSEvent) -> NSMenu? {
        onActivate?()
        if let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            if !selectionIndexPaths.contains(path) { selectionIndexPaths = [path] }
        } else {
            deselectAll(nil)
        }
        return super.menu(for: event)
    }
    /// Resolves the folder that would receive a drop at the given point (a folder item or the current directory).
    var dropTarget: ((NSPoint) -> URL?)?
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let target = dropTarget?(convert(sender.draggingLocation, from: nil)) else { return [] }
        return DropPolicy.operation(sender, destination: target)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let point = convert(sender.draggingLocation, from: nil)
        let urls = DropPolicy.fileURLs(sender)
        guard !urls.isEmpty, let onDrop, let target = dropTarget?(point) else { return false }
        let operation = DropPolicy.operation(sender, destination: target)
        guard !operation.isEmpty else { return false }
        onActivate?(); onDrop(urls, point, operation == .move); return true
    }
}

/// Each column loads just its own directory asynchronously. Descendants are discarded
/// as soon as an ancestor selection changes; only the rightmost column watches changes.
final class ColumnBrowserView: NSView {
    var onActivate: (() -> Void)?
    var onLocationChange: ((URL) -> Void)?
    var onUserLocationChange: ((URL) -> Void)?
    var onOpenFile: ((URL) -> Void)?
    var onNavigateFolder: ((URL) -> Void)?
    var onOpenInNewTab: ((URL) -> Void)?
    var onAction: ((String) -> Void)?
    /// Called with dropped file URLs, the receiving folder and whether the drop is a move.
    var onDropURLs: (([URL], URL, Bool) -> Void)?
    var menuTemplate: NSMenu?
    var showHidden = false
    var sort: FileSort = .name
    var ascending = true
    private let scroll = NSScrollView()
    private let strip = NSStackView()
    private var columns: [DirectoryColumn] = []
    private var selectedColumn: DirectoryColumn?
    var selectedURLs: [URL] { selectedColumn?.selectedURLs ?? [] }
    var diagnosticEntryCount: Int { columns.last?.entryCount ?? 0 }
    var diagnosticURLs: [URL] { columns.last?.diagnosticURLs ?? [] }
    var diagnosticLastTable: NSTableView? { columns.last?.table }
    var directoryURL: URL? { columns.last?.url }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scroll.hasHorizontalScroller = true; scroll.hasVerticalScroller = false; scroll.translatesAutoresizingMaskIntoConstraints = false; addSubview(scroll)
        strip.orientation = .horizontal; strip.alignment = .top; strip.spacing = 1; strip.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = strip
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            strip.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            strip.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            strip.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func open(_ url: URL, selecting selection: Set<URL> = []) {
        close()
        append(url, selecting: selection)
    }
    func close() {
        for c in columns { c.cancel(); strip.removeArrangedSubview(c.root); c.root.removeFromSuperview() }
        columns.removeAll(); selectedColumn = nil
    }
    func refresh() {
        for column in columns {
            column.hidden = showHidden
            column.sort = sort
            column.ascending = ascending
            column.load()
        }
    }
    func selectAllFiles() { selectedColumn?.table.selectAll(nil) }
    func focusFiles() { if let table = (selectedColumn ?? columns.last)?.table { window?.makeFirstResponder(table) } }
    func setFilter(_ text: String) { columns.last?.setFilter(text) }
    func selectURLs(_ urls: Set<URL>) { (selectedColumn ?? columns.last)?.selectURLs(urls) }
    func openSelection() {
        guard let c = selectedColumn, let item = c.selectedEntries.first else { return }
        if FileOpenGesture.requestsNewTab(NSApp.currentEvent), item.isDirectory && !item.isPackage {
            onOpenInNewTab?(item.url)
            return
        }
        if item.isDirectory && !item.isPackage {
            if let onNavigateFolder { onNavigateFolder(item.url) } else { select(c) }
        } else {
            onOpenFile?(item.url)
        }
    }
    private func updateColumnHighlights() {
        let active = selectedColumn ?? columns.last
        for (idx, col) in columns.enumerated() {
            col.setActiveColumn(col === active, index: idx + 1, total: columns.count)
        }
    }
    private func announceLocation(_ url: URL, userInitiated: Bool) {
        if userInitiated { onUserLocationChange?(url) }
        onLocationChange?(url)
    }
    private func location(for column: DirectoryColumn) -> URL {
        if column.selectedEntries.count == 1, let item = column.selectedEntries.first,
           item.isDirectory && !item.isPackage { return item.url }
        return column.url
    }
    private func append(_ url: URL, selecting selection: Set<URL> = [], activateSelection: Bool = true, userInitiated: Bool = false) {
        columns.last?.stopWatching()
        let column = DirectoryColumn(url: url, hidden: showHidden, sort: sort, ascending: ascending)
        column.table.menu = menuTemplate
        column.onActivate = { [weak self, weak column] in
            guard let self, let column else { return }
            self.selectedColumn = column
            self.updateColumnHighlights()
            self.onActivate?()
            // Mouse activation happens before its row-selection notification. Defer location
            // until the new selection is known so one click adds just one history entry.
            DispatchQueue.main.async { [weak self, weak column] in
                guard let self, let column, self.selectedColumn === column else { return }
                self.announceLocation(self.location(for: column), userInitiated: true)
            }
        }
        column.onSelection = { [weak self, weak column] in guard let column else { return }; self?.select(column, userInitiated: true) }
        column.onRestoredSelection = { [weak self, weak column] in
            guard let self, let column, self.selectedColumn === column else { return }
            self.select(column, userInitiated: false)
        }
        column.onOpen = { [weak self, weak column] in guard let self, let column else { return }; self.selectedColumn = column; self.updateColumnHighlights(); self.openSelection() }
        column.onDrop = { [weak self] urls, target, move in self?.onActivate?(); self?.onDropURLs?(urls, target, move) }
        column.table.onKey = { [weak self] event in
            if event.keyCode == 49 && event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty { self?.onAction?("quickLook"); return true }
            if event.keyCode == 36 { self?.onAction?("rename"); return true }
            if event.modifierFlags.contains(.command) {
                switch event.keyCode {
                case 125: self?.openSelection(); return true
                case 126: self?.onAction?("goUp"); return true
                case 51: self?.onAction?("trash"); return true
                default: break
                }
            }
            return false
        }
        columns.append(column); strip.addArrangedSubview(column.root)
        if activateSelection { selectedColumn = column }
        updateColumnHighlights()
        column.root.widthAnchor.constraint(equalToConstant: 225).isActive = true
        column.root.heightAnchor.constraint(equalTo: strip.heightAnchor).isActive = true
        column.selectURLs(selection)
        column.load()
        needsLayout = true; layoutSubtreeIfNeeded(); scroll.contentView.scrollToVisible(column.root.frame)
        announceLocation(url, userInitiated: userInitiated)
    }
    private func select(_ column: DirectoryColumn, userInitiated: Bool = true) {
        guard let index = columns.firstIndex(where: { $0 === column }) else { return }
        selectedColumn = column; updateColumnHighlights(); if userInitiated { onActivate?() }
        if index + 1 < columns.count {
            for c in columns[(index + 1)...] { c.cancel(); strip.removeArrangedSubview(c.root); c.root.removeFromSuperview() }
            columns.removeSubrange((index + 1)...)
        }
        if let item = column.selectedEntries.first, column.selectedEntries.count == 1, item.isDirectory && !item.isPackage {
            // The highlighted folder remains the operation target while its contents load.
            append(item.url, activateSelection: false, userInitiated: userInitiated)
        } else {
            updateColumnHighlights()
            column.startWatching()
            announceLocation(column.url, userInitiated: userInitiated)
        }
    }
}

@MainActor private final class DirectoryColumn: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let url: URL
    let root = NSView()
    let table = FileTable()
    var onActivate: (() -> Void)?
    var onSelection: (() -> Void)?
    var onRestoredSelection: (() -> Void)?
    var onOpen: (() -> Void)?
    var onDrop: (([URL], URL, Bool) -> Void)?
    private let headerBar = NSView()
    private let badge = NSTextField(labelWithString: "")
    private let titleLabel: NSTextField
    private let status = NSTextField(labelWithString: "正在读取…")
    private var entries: [FileEntry] = [], visible: [FileEntry] = []
    private var task: Task<Void, Never>?
    private var watcher: DirectoryWatcher?
    private var watchEnabled = true
    var hidden: Bool
    var sort: FileSort
    var ascending: Bool
    private var query = ""
    private var pendingSelection: Set<URL>?
    private var updatingSelection = false
    private var selectionRevision = 0
    var selectedEntries: [FileEntry] { table.selectedRowIndexes.compactMap { visible.indices.contains($0) ? visible[$0] : nil } }
    var selectedURLs: [URL] { selectedEntries.map(\.url) }
    var entryCount: Int { visible.count }
    var diagnosticURLs: [URL] { visible.map(\.url) }

    init(url: URL, hidden: Bool, sort: FileSort, ascending: Bool) {
        self.url = url; self.hidden = hidden; self.sort = sort; self.ascending = ascending
        self.titleLabel = NSTextField(labelWithString: url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent)
        super.init()
        root.wantsLayer = true
        headerBar.wantsLayer = true
        headerBar.layer?.cornerRadius = 5
        badge.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 4
        titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        let headerRow = NSStackView(views: [badge, titleLabel])
        headerRow.orientation = .horizontal; headerRow.spacing = 6; headerRow.alignment = .centerY
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(headerRow)
        headerBar.heightAnchor.constraint(equalToConstant: 24).isActive = true
        NSLayoutConstraint.activate([
            headerRow.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 6),
            headerRow.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -6),
            headerRow.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor)
        ])

        table.delegate = self; table.dataSource = self; table.headerView = nil; table.rowHeight = 26
        table.allowsMultipleSelection = true; table.usesAlternatingRowBackgroundColors = true
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")); col.width = 215; table.addTableColumn(col)
        table.target = self; table.doubleAction = #selector(openItem)
        table.onActivate = { [weak self] in self?.onActivate?() }
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: false)
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.registerForDraggedTypes([.fileURL])
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.documentView = table
        status.font = .systemFont(ofSize: 10); status.textColor = .secondaryLabelColor; status.lineBreakMode = .byTruncatingMiddle
        let stack = NSStackView(views: [headerBar, scroll, status]); stack.orientation = .vertical; stack.spacing = 4; stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 3),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -3),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -3)
        ])
        for child in [headerBar, scroll, status] { child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    }
    deinit { task?.cancel(); watcher?.cancel() }

    func setActiveColumn(_ isActive: Bool, index: Int, total: Int) {
        badge.stringValue = " \(index)/\(total) "
        badge.textColor = isActive ? .white : .secondaryLabelColor
        badge.layer?.backgroundColor = (isActive ? NSColor.controlAccentColor : NSColor.quaternaryLabelColor).cgColor
        titleLabel.textColor = isActive ? .controlAccentColor : .secondaryLabelColor
        headerBar.layer?.backgroundColor = (isActive ? NSColor.controlAccentColor.withAlphaComponent(0.12) : NSColor.clear).cgColor
        root.layer?.borderWidth = isActive ? 1.5 : 0.5
        root.layer?.borderColor = (isActive ? NSColor.controlAccentColor.withAlphaComponent(0.65) : NSColor.separatorColor.withAlphaComponent(0.4)).cgColor
    }

    func load() {
        task?.cancel()
        let selection = pendingSelection ?? Set(selectedURLs.map(FileSelection.key))
        let selectionRevision = self.selectionRevision
        pendingSelection = selection
        let url = self.url, hidden = self.hidden, sort = self.sort, ascending = self.ascending
        task = Task { [weak self] in
            do {
                let result = try await DirectoryScanner.scan(url, showHidden: hidden, sort: sort, ascending: ascending)
                guard let self, !Task.isCancelled else { return }
                let finalSelection = self.selectionRevision == selectionRevision ? selection : Set(self.selectedURLs.map(FileSelection.key))
                self.entries = result
                self.applyFilter(self.query, preserving: finalSelection)
                self.pendingSelection = nil
                if !finalSelection.isEmpty { self.onRestoredSelection?() }
                if self.watchEnabled { self.installWatcher() }
            } catch { guard let self, !Task.isCancelled else { return }; self.status.stringValue = error.localizedDescription }
        }
    }
    func cancel() { task?.cancel(); task = nil; stopWatching() }
    func setFilter(_ text: String) {
        applyFilter(text, preserving: pendingSelection ?? Set(selectedURLs.map(FileSelection.key)))
    }
    func selectURLs(_ urls: Set<URL>) {
        pendingSelection = Set(urls.map(FileSelection.key))
        applyFilter(query, preserving: pendingSelection ?? [])
    }
    private func applyFilter(_ text: String, preserving selection: Set<URL>) {
        updatingSelection = true
        defer { updatingSelection = false }
        query = text
        visible = text.isEmpty ? entries : entries.filter { $0.name.localizedCaseInsensitiveContains(text) }
        table.reloadData()
        let rows = IndexSet(visible.indices.filter { selection.contains(FileSelection.key(visible[$0].url)) })
        table.selectRowIndexes(rows, byExtendingSelection: false)
        status.stringValue = "\(visible.count) 项"
    }
    func stopWatching() { watchEnabled = false; watcher?.cancel(); watcher = nil }
    func startWatching() { watchEnabled = true; installWatcher() }
    private func installWatcher() { watcher?.cancel(); watcher = try? DirectoryWatcher(url: url) { [weak self] in self?.load() } }
    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard visible.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("columnCell")
        let cell: NSTableCellView
        if let reuse = table.makeView(withIdentifier: id, owner: self) as? NSTableCellView {
            cell = reuse
        } else {
            cell = NSTableCellView(); cell.identifier = id
            let icon = NSImageView(); icon.translatesAutoresizingMaskIntoConstraints = false
            icon.imageScaling = .scaleProportionallyUpOrDown
            cell.addSubview(icon); cell.imageView = icon
            let label = NSTextField(labelWithString: ""); label.font = .systemFont(ofSize: 12); label.lineBreakMode = .byTruncatingMiddle
            label.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(label); cell.textField = label
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        let item = visible[row]
        let suffix = (item.isDirectory && !item.isPackage) ? " ▸" : ""
        if item.tags.isEmpty {
            cell.textField?.stringValue = item.name + suffix
            cell.textField?.textColor = .labelColor
        } else {
            let attr = NSMutableAttributedString(string: item.name + " ", attributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 12)])
            for tag in item.tags.prefix(3) {
                attr.append(NSAttributedString(string: "●", attributes: [.foregroundColor: TagColorHelper.color(for: tag), .font: NSFont.systemFont(ofSize: 9)]))
            }
            if !suffix.isEmpty {
                attr.append(NSAttributedString(string: suffix, attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 12)]))
            }
            cell.textField?.attributedStringValue = attr
        }
        cell.imageView?.identifier = NSUserInterfaceItemIdentifier(item.url.path)
        if let cached = AppIconCache.shared.cachedIcon(for: item.url) {
            cell.imageView?.contentTintColor = nil
            cell.imageView?.image = cached
        } else {
            cell.imageView?.image = NSImage(systemSymbolName: item.isDirectory ? (item.isPackage ? "shippingbox.fill" : "folder.fill") : "doc", accessibilityDescription: nil)
            cell.imageView?.contentTintColor = item.isDirectory ? .systemBlue : .secondaryLabelColor
            AppIconCache.shared.request(item.url) { [weak cell] image in
                guard cell?.imageView?.identifier?.rawValue == item.url.path else { return }
                cell?.imageView?.contentTintColor = nil
                cell?.imageView?.image = image
            }
        }
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updatingSelection else { return }
        selectionRevision += 1
        pendingSelection = nil
        onSelection?()
    }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? { visible.indices.contains(row) ? visible[row].url as NSURL : nil }
    private func dropFolder(row: Int, operation: NSTableView.DropOperation) -> URL? {
        if operation == .on, visible.indices.contains(row), visible[row].isDirectory, !visible[row].isPackage { return visible[row].url }
        return nil
    }
    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        let folder = dropFolder(row: row, operation: dropOperation)
        if folder == nil { tableView.setDropRow(-1, dropOperation: .on) }
        return DropPolicy.operation(info, destination: folder ?? url)
    }
    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let urls = DropPolicy.fileURLs(info)
        let target = dropFolder(row: row, operation: dropOperation) ?? url
        let operation = DropPolicy.operation(info, destination: target)
        guard !urls.isEmpty, !operation.isEmpty, let onDrop else { return false }
        onDrop(urls, target, operation == .move); return true
    }
    @objc private func openItem() { onOpen?() }
}

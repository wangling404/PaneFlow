import AppKit
import CoreServices
import Darwin
import UniformTypeIdentifiers

enum DefaultFolderAppManager {
    private static let prefKey = "prefer.paneflow.default.folder"
    private static let suppressPromptKey = "suppress.reveal.default.prompt"

    static var isPaneFlowDefaultForFolders: Bool {
        isDefaultApplication(at: Bundle.main.bundleURL,
                             bundleIdentifier: Bundle.main.bundleIdentifier ?? "local.paneflow.app")
    }

    static var shouldPromptOnRevealInFinder: Bool {
        get { !UserDefaults.standard.bool(forKey: suppressPromptKey) }
        set { UserDefaults.standard.set(!newValue, forKey: suppressPromptKey) }
    }

    static func setPaneFlowAsDefaultForFolders(completion: ((Bool) -> Void)? = nil) {
        setDefaultApplication(at: Bundle.main.bundleURL,
                              bundleIdentifier: Bundle.main.bundleIdentifier ?? "local.paneflow.app",
                              paneFlowPreferred: true, completion: completion)
    }

    static func restoreFinderAsDefaultForFolders(completion: ((Bool) -> Void)? = nil) {
        guard let finderURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") else {
            DispatchQueue.main.async { completion?(false) }
            return
        }
        setDefaultApplication(at: finderURL, bundleIdentifier: "com.apple.finder",
                              paneFlowPreferred: false, completion: completion)
    }

    private static func isDefaultApplication(at applicationURL: URL, bundleIdentifier: String,
                                             for type: UTType = .folder) -> Bool {
        guard let defaultURL = NSWorkspace.shared.urlForApplication(toOpen: type) else { return false }
        if defaultURL.resolvingSymlinksInPath().standardizedFileURL == applicationURL.resolvingSymlinksInPath().standardizedFileURL {
            return true
        }
        return Bundle(url: defaultURL)?.bundleIdentifier == bundleIdentifier
    }

    private static func setDefaultApplication(at applicationURL: URL, bundleIdentifier: String,
                                              paneFlowPreferred: Bool, completion: ((Bool) -> Void)?) {
        let folderStatus = LSSetDefaultRoleHandlerForContentType("public.folder" as CFString, .all, bundleIdentifier as CFString)
        let directoryStatus = LSSetDefaultRoleHandlerForContentType("public.directory" as CFString, .all, bundleIdentifier as CFString)
        NSWorkspace.shared.setDefaultApplication(at: applicationURL, toOpen: .folder) { error in
            DispatchQueue.main.async {
                let succeeded = folderStatus == noErr && directoryStatus == noErr && error == nil
                    && isDefaultApplication(at: applicationURL, bundleIdentifier: bundleIdentifier)
                    && isDefaultApplication(at: applicationURL, bundleIdentifier: bundleIdentifier, for: .directory)
                if succeeded { UserDefaults.standard.set(paneFlowPreferred, forKey: prefKey) }
                completion?(succeeded)
            }
        }
    }
}

struct PaneTabState: Codable {
    var path: String
    var history: [String] = []
    var forward: [String] = []
    var mode: Int = 0
    var filter: String? = nil
    var tag: String? = nil
    var sort: String? = nil
    var ascending: Bool? = nil
    var hidden: Bool? = nil
}

enum TagColorHelper {
    static let standardTags: [(name: String, color: NSColor)] = [
        ("红色", .systemRed),
        ("橙色", .systemOrange),
        ("黄色", .systemYellow),
        ("绿色", .systemGreen),
        ("蓝色", .systemBlue),
        ("紫色", .systemPurple),
        ("灰色", .systemGray)
    ]

    private static let lock = NSLock()
    private static var finderColorCodes: [String: Int] = {
        (SmokeCheck.preferences.dictionary(forKey: "finder.tag.colors.v1") as? [String: Int]) ?? [:]
    }()
    private static var taggedURLsByTag: [String: Set<URL>] = [:]

    static func recordTaggedURL(_ url: URL, tags: [String]) {
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        let cleanTags = Set(tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        lock.lock()
        defer { lock.unlock() }
        for (existingTag, var set) in taggedURLsByTag {
            if !cleanTags.contains(existingTag) && set.remove(canonical) != nil {
                taggedURLsByTag[existingTag] = set
            }
        }
        for tag in cleanTags {
            taggedURLsByTag[tag, default: []].insert(canonical)
        }
    }

    static func knownURLs(for tag: String) -> [URL] {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        lock.lock()
        let urls = Array(taggedURLsByTag[trimmed] ?? [])
        lock.unlock()
        return urls
    }

    static func colorForFinderCode(_ code: Int) -> NSColor? {
        switch code {
        case 1: return .systemGray
        case 2: return .systemGreen
        case 3: return .systemPurple
        case 4: return .systemBlue
        case 5: return .systemYellow
        case 6: return .systemRed
        case 7: return .systemOrange
        default: return nil
        }
    }

    static func finderColorCode(for tag: String) -> Int? {
        lock.lock()
        let cached = finderColorCodes[tag]
        lock.unlock()
        if let cached, (1...7).contains(cached) { return cached }
        switch tag {
        case "灰色": return 1
        case "绿色": return 2
        case "紫色": return 3
        case "蓝色": return 4
        case "黄色": return 5
        case "红色": return 6
        case "橙色": return 7
        default: return nil
        }
    }

    static func recordFinderColorCode(_ code: Int, for tag: String) {
        guard !tag.isEmpty, (1...7).contains(code) else { return }
        lock.lock()
        defer { lock.unlock() }
        let changed = finderColorCodes[tag] != code
        if changed { finderColorCodes[tag] = code }
        if changed {
            SmokeCheck.preferences.set(finderColorCodes, forKey: "finder.tag.colors.v1")
        }
    }

    /// Reads the raw `com.apple.metadata:_kMDItemUserTags` extended attribute written by macOS Finder (`"TagName\nColorIndex"`).
    @discardableResult
    static func harvestFinderTags(from url: URL) -> [String] {
        let path = url.path
        let attrName = "com.apple.metadata:_kMDItemUserTags"
        let length = getxattr(path, attrName, nil, 0, 0, XATTR_NOFOLLOW)
        var names: [String] = []
        if length > 0 {
            var buffer = Data(count: length)
            let readBytes = buffer.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return getxattr(path, attrName, base, length, 0, XATTR_NOFOLLOW)
            }
            if readBytes > 0,
               let rawList = try? PropertyListSerialization.propertyList(from: buffer, options: [], format: nil) as? [String] {
                for entry in rawList {
                    let parts = entry.split(separator: "\n", omittingEmptySubsequences: false)
                    let name = String(parts.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { continue }
                    if !names.contains(name) { names.append(name) }
                    if parts.count > 1, let code = Int(parts[1]), (1...7).contains(code) {
                        recordFinderColorCode(code, for: name)
                    }
                }
            }
        }
        if let resourceTags = (try? url.resourceValues(forKeys: [.tagNamesKey]))?.tagNames {
            for raw in resourceTags {
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty && !names.contains(name) {
                    names.append(name)
                }
            }
        }
        recordTaggedURL(url, tags: names)
        return names
    }

    /// Writes tags to the file AND preserves Finder's `"TagName\nColorIndex"` xattr format so Finder displays the exact same color dot.
    static func applyTagsWithFinderColors(_ tags: [String], to url: URL) throws {
        try writeTags(tags, to: url, preserving: rawFinderTags(at: url))
    }

    /// Renames a tag on one file, retaining that file's color and all unrelated tags.
    @discardableResult
    static func renameTag(_ oldTag: String, to newTag: String, on url: URL) throws -> Bool {
        guard !oldTag.isEmpty, !newTag.isEmpty, oldTag != newTag else { return false }
        let raw = try rawFinderTags(at: url)
        let names = raw.isEmpty
            ? ((try url.resourceValues(forKeys: [.tagNamesKey])).tagNames ?? [])
            : raw.map { String($0.split(separator: "\n", omittingEmptySubsequences: false).first ?? "") }
        guard names.contains(oldTag) else { return false }
        let hasNewTag = names.contains(newTag)
        let preserved = raw.compactMap { entry -> String? in
            let name = String(entry.split(separator: "\n", omittingEmptySubsequences: false).first ?? "")
            guard name == oldTag else { return entry }
            guard !hasNewTag else { return nil }
            return newTag + entry.dropFirst(oldTag.count)
        }
        try writeTags(names.map { $0 == oldTag ? newTag : $0 }, to: url, preserving: preserved)
        return true
    }

    private static func rawFinderTags(at url: URL) throws -> [String] {
        let attribute = "com.apple.metadata:_kMDItemUserTags"
        let length = getxattr(url.path, attribute, nil, 0, 0, XATTR_NOFOLLOW)
        if length < 0 {
            if errno == ENOATTR { return [] }
            throw tagAttributeError(at: url)
        }
        guard length > 0 else { return [] }
        var buffer = Data(count: length)
        let count = buffer.withUnsafeMutableBytes { bytes -> Int in
            guard let base = bytes.baseAddress else { return -1 }
            return getxattr(url.path, attribute, base, length, 0, XATTR_NOFOLLOW)
        }
        guard count >= 0 else { throw tagAttributeError(at: url) }
        buffer.count = count
        guard let entries = try PropertyListSerialization.propertyList(from: buffer, options: [], format: nil) as? [String] else {
            throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.propertyListReadCorrupt.rawValue,
                          userInfo: [NSFilePathErrorKey: url.path])
        }
        return entries
    }

    private static func writeTags(_ tags: [String], to url: URL, preserving existing: [String]) throws {
        var seen = Set<String>()
        let clean = tags.filter { !$0.isEmpty && seen.insert($0).inserted }
        var rawByName: [String: String] = [:]
        for entry in existing {
            let name = String(entry.split(separator: "\n", omittingEmptySubsequences: false).first ?? "")
            rawByName[name] = entry
        }
        let rawEntries = clean.map { name -> String in
            if let original = rawByName[name] { return original }
            if let code = finderColorCode(for: name) { return "\(name)\n\(code)" }
            return name
        }
        let data = try PropertyListSerialization.data(fromPropertyList: rawEntries, format: .binary, options: 0)
        try (url as NSURL).setResourceValue(clean, forKey: .tagNamesKey)
        let result = data.withUnsafeBytes { bytes -> Int32 in
            guard let base = bytes.baseAddress else { return -1 }
            return setxattr(url.path, "com.apple.metadata:_kMDItemUserTags", base, data.count, 0, XATTR_NOFOLLOW)
        }
        guard result == 0 else { throw tagAttributeError(at: url) }
        recordTaggedURL(url, tags: clean)
    }

    private static func tagAttributeError(at url: URL) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
    }

    /// Reads Finder's sidebar favorite tags and known tags from `com.apple.finder` preferences.
    static func finderSidebarTags() -> [String] {
        guard let finderDefaults = UserDefaults(suiteName: "com.apple.finder") else { return [] }
        finderDefaults.synchronize()
        var result: [String] = []
        if let favs = finderDefaults.stringArray(forKey: "FavoriteTagNames") {
            for tag in favs {
                let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && !result.contains(trimmed) && !trimmed.hasPrefix("PaneFlow-smoke-") {
                    result.append(trimmed)
                }
            }
        }
        if let viewSettings = finderDefaults.dictionary(forKey: "ViewSettingsDictionary") {
            let suffix = "_Tag_ViewSettings"
            for key in viewSettings.keys.sorted() where key.hasSuffix(suffix) {
                let tag = String(key.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tag.isEmpty && !result.contains(tag) && !tag.hasPrefix("PaneFlow-smoke-") {
                    result.append(tag)
                }
            }
        }
        return result
    }

    /// Syncs added/renamed/removed sidebar tag to Finder's `FavoriteTagNames` preference when running outside smoke test.
    static func syncTagChangeToFinder(add addedTag: String? = nil, remove removedTag: String? = nil) {
        guard SmokeCheck.output == nil,
              let finderDefaults = UserDefaults(suiteName: "com.apple.finder") else { return }
        var favs = finderDefaults.stringArray(forKey: "FavoriteTagNames") ?? [""]
        if let removedTag {
            favs.removeAll { $0 == removedTag }
        }
        if let addedTag, !addedTag.isEmpty, !favs.contains(addedTag) {
            favs.append(addedTag)
        }
        finderDefaults.set(favs, forKey: "FavoriteTagNames")
        finderDefaults.synchronize()
    }

    static func color(for tag: String) -> NSColor {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        if let code = finderColorCode(for: trimmed), let finderColor = colorForFinderCode(code) {
            return finderColor
        }
        let lower = trimmed.lowercased()
        if lower.contains("红") || lower == "red" || lower.contains("重要") || lower.contains("紧急") { return .systemRed }
        if lower.contains("橙") || lower == "orange" || lower.contains("待办") || lower.contains("工作") { return .systemOrange }
        if lower.contains("黄") || lower == "yellow" || lower.contains("注意") { return .systemYellow }
        if lower.contains("绿") || lower == "green" || lower.contains("个人") || lower.contains("完成") { return .systemGreen }
        if lower.contains("蓝") || lower == "blue" || lower.contains("项目") || lower.contains("文档") { return .systemBlue }
        if lower.contains("紫") || lower == "purple" || lower.contains("笔记") || lower.contains("灵感") { return .systemPurple }
        if lower.contains("灰") || lower == "gray" || lower == "grey" || lower.contains("归档") { return .systemGray }
        let palette: [NSColor] = [.systemBlue, .systemTeal, .systemIndigo, .systemPink, .systemMint, .systemCyan, .systemOrange, .systemPurple]
        let hash = abs(lower.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) })
        return palette[hash % palette.count]
    }

    static func dotImage(for tag: String, diameter: CGFloat = 10) -> NSImage {
        let color = self.color(for: tag)
        let size = NSSize(width: diameter + 2, height: diameter + 2)
        return NSImage(size: size, flipped: false) { rect in
            let circleRect = rect.insetBy(dx: 1, dy: 1)
            let path = NSBezierPath(ovalIn: circleRect)
            color.setFill()
            path.fill()
            NSColor.black.withAlphaComponent(0.15).setStroke()
            path.lineWidth = 0.5
            path.stroke()
            return true
        }
    }

    static func attributedTags(_ tags: [String]) -> NSAttributedString {
        guard !tags.isEmpty else { return NSAttributedString(string: "") }
        let result = NSMutableAttributedString()
        for (index, tag) in tags.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: "  ", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
            }
            let dot = NSAttributedString(string: "● ", attributes: [
                .foregroundColor: color(for: tag),
                .font: NSFont.systemFont(ofSize: 10, weight: .bold)
            ])
            let text = NSAttributedString(string: tag, attributes: [
                .foregroundColor: NSColor.labelColor,
                .font: NSFont.systemFont(ofSize: 11.5)
            ])
            result.append(dot)
            result.append(text)
        }
        return result
    }
}

final class TagDotBarView: NSView {
    private let activeTags: Set<String>
    private let hasAnyTags: Bool
    private let onToggleTag: (String) -> Void
    private let onClearTags: () -> Void

    init(activeTags: Set<String>, hasAnyTags: Bool? = nil, onToggleTag: @escaping (String) -> Void, onClearTags: @escaping () -> Void) {
        self.activeTags = activeTags
        self.hasAnyTags = hasAnyTags ?? !activeTags.isEmpty
        self.onToggleTag = onToggleTag
        self.onClearTags = onClearTags
        super.init(frame: NSRect(x: 0, y: 0, width: 248, height: 30))
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let title = NSTextField(labelWithString: "标签")
        title.font = .systemFont(ofSize: 12)
        title.textColor = .secondaryLabelColor
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(title)

        for (index, entry) in TagColorHelper.standardTags.enumerated() {
            let btn = TagCircleButton(tagTitle: entry.name, dotColor: entry.color, isSelectedTag: activeTags.contains(entry.name))
            btn.tag = index
            btn.target = self
            btn.action = #selector(tagClicked(_:))
            btn.toolTip = activeTags.contains(entry.name) ? "移除「\(entry.name)」标签" : "添加「\(entry.name)」标签"
            row.addArrangedSubview(btn)
        }
        if hasAnyTags {
            let clearBtn = NSButton(image: NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "清除标签")!, target: self, action: #selector(clearClicked))
            clearBtn.isBordered = false
            clearBtn.toolTip = "清除所有标签"
            clearBtn.contentTintColor = .secondaryLabelColor
            clearBtn.widthAnchor.constraint(equalToConstant: 18).isActive = true
            clearBtn.heightAnchor.constraint(equalToConstant: 18).isActive = true
            row.addArrangedSubview(clearBtn)
        }
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @objc private func tagClicked(_ sender: NSButton) {
        guard TagColorHelper.standardTags.indices.contains(sender.tag) else { return }
        let name = TagColorHelper.standardTags[sender.tag].name
        enclosingMenuItem?.menu?.cancelTracking()
        onToggleTag(name)
    }

    @objc private func clearClicked() {
        enclosingMenuItem?.menu?.cancelTracking()
        onClearTags()
    }
}

private final class TagCircleButton: NSButton {
    private let dotColor: NSColor
    private let isSelectedTag: Bool
    private var hovered = false

    init(tagTitle: String, dotColor: NSColor, isSelectedTag: Bool) {
        self.dotColor = dotColor
        self.isSelectedTag = isSelectedTag
        super.init(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        title = ""
        isBordered = false
        setAccessibilityLabel(tagTitle)
        widthAnchor.constraint(equalToConstant: 18).isActive = true
        heightAnchor.constraint(equalToConstant: 18).isActive = true
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let inset: CGFloat = hovered ? 1.5 : 2.5
        let circleRect = bounds.insetBy(dx: inset, dy: inset)
        let path = NSBezierPath(ovalIn: circleRect)
        dotColor.setFill()
        path.fill()
        if isSelectedTag || hovered {
            (isSelectedTag ? NSColor.labelColor : NSColor.secondaryLabelColor).setStroke()
            path.lineWidth = isSelectedTag ? 1.6 : 1.0
            path.stroke()
        }
        if isSelectedTag {
            let inner = NSBezierPath(ovalIn: bounds.insetBy(dx: 6.2, dy: 6.2))
            NSColor.white.setFill()
            inner.fill()
        }
    }
}

struct ExternalAppInfo: Equatable {
    let name: String
    let url: URL
    let bundleIdentifier: String?
}

enum ExternalAppDetector {
    private static let terminalCandidates: [(name: String, bundleIDs: [String], paths: [String])] = [
        ("iTerm", ["com.googlecode.iterm2"], ["/Applications/iTerm.app"]),
        ("Warp", ["dev.warp.Warp-Stable"], ["/Applications/Warp.app"]),
        ("Ghostty", ["com.mitchellh.ghostty"], ["/Applications/Ghostty.app"]),
        ("Tabby", ["org.tabby"], ["/Applications/Tabby.app"]),
        ("Kitty", ["net.kovidgoyal.kitty"], ["/Applications/kitty.app"]),
        ("Alacritty", ["org.alacritty"], ["/Applications/Alacritty.app"]),
        ("OrcaTerm", ["com.orcaterm.app"], ["/Applications/OrcaTerm.app"]),
        ("Termius", ["com.termius-dmg.mac"], ["/Applications/Termius.app"]),
        ("系统终端 (Terminal)", ["com.apple.Terminal"], ["/System/Applications/Utilities/Terminal.app", "/Applications/Utilities/Terminal.app"])
    ]

    private static let editorCandidates: [(name: String, bundleIDs: [String], paths: [String])] = [
        ("Cursor", ["com.todesktop.230313mzl4w4u92"], ["/Applications/Cursor.app"]),
        ("Antigravity", ["com.google.antigravity"], ["/Applications/Antigravity.app", "/Applications/Antigravity IDE.app"]),
        ("Visual Studio Code", ["com.microsoft.VSCode"], ["/Applications/Visual Studio Code.app"]),
        ("VS Code Insiders", ["com.microsoft.VSCodeInsiders"], ["/Applications/Visual Studio Code - Insiders.app"]),
        ("VSCodium", ["com.vscodium"], ["/Applications/VSCodium.app"]),
        ("Trae", ["com.trae.app"], ["/Applications/Trae.app", "/Applications/Trae CN.app", "/Applications/TRAE SOLO.app", "/Applications/TRAE SOLO CN.app"]),
        ("Qoder IDE", ["com.qoder.ide"], ["/Applications/Qoder IDE.app"]),
        ("Zed", ["dev.zed.Zed"], ["/Applications/Zed.app"]),
        ("ZCode", ["com.zcode.app"], ["/Applications/ZCode.app"]),
        ("Windsurf", ["com.exafunction.windsurf"], ["/Applications/Windsurf.app"]),
        ("Sublime Text", ["com.sublimetext.4", "com.sublimetext.3"], ["/Applications/Sublime Text.app"]),
        ("IntelliJ IDEA", ["com.jetbrains.intellij", "com.jetbrains.intellij.ce"], ["/Applications/IntelliJ IDEA.app", "/Applications/IntelliJ IDEA CE.app"]),
        ("Android Studio", ["com.google.android.studio"], ["/Applications/Android Studio.app"]),
        ("CotEditor", ["com.coteditor.CotEditor"], ["/Applications/CotEditor.app"]),
        ("Typora", ["abnerworks.Typora"], ["/Applications/Typora.app"]),
        ("MarkText", ["com.github.marktext.marktext"], ["/Applications/MarkText.app"]),
        ("Obsidian", ["md.obsidian"], ["/Applications/Obsidian.app"]),
        ("Xcode", ["com.apple.dt.Xcode"], ["/Applications/Xcode.app"]),
        ("文本编辑 (TextEdit)", ["com.apple.TextEdit"], ["/System/Applications/TextEdit.app"])
    ]

    static func installedTerminals() -> [ExternalAppInfo] {
        resolveCandidates(terminalCandidates)
    }

    static func installedEditors() -> [ExternalAppInfo] {
        resolveCandidates(editorCandidates)
    }

    private static func resolveCandidates(_ list: [(name: String, bundleIDs: [String], paths: [String])]) -> [ExternalAppInfo] {
        var found: [ExternalAppInfo] = []
        var seenPaths = Set<String>()
        for item in list {
            var resolvedURL: URL?
            for path in item.paths where FileManager.default.fileExists(atPath: path) {
                resolvedURL = URL(fileURLWithPath: path)
                break
            }
            if resolvedURL == nil {
                for id in item.bundleIDs {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                        resolvedURL = url
                        break
                    }
                }
            }
            if let url = resolvedURL?.standardizedFileURL, seenPaths.insert(url.path).inserted {
                let bundle = Bundle(url: url)
                let displayName = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
                found.append(ExternalAppInfo(name: displayName.isEmpty ? item.name : displayName, url: url, bundleIdentifier: bundle?.bundleIdentifier))
            }
        }
        return found
    }

    static var preferredTerminal: ExternalAppInfo? {
        get {
            let terminals = installedTerminals()
            if let saved = UserDefaults.standard.string(forKey: "preferred.terminal.path"),
               FileManager.default.fileExists(atPath: saved) {
                let url = URL(fileURLWithPath: saved)
                return terminals.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL })
                    ?? ExternalAppInfo(name: url.deletingPathExtension().lastPathComponent, url: url, bundleIdentifier: Bundle(url: url)?.bundleIdentifier)
            }
            return terminals.first
        }
        set {
            UserDefaults.standard.set(newValue?.url.path, forKey: "preferred.terminal.path")
        }
    }

    static var preferredEditor: ExternalAppInfo? {
        get {
            let editors = installedEditors()
            if let saved = UserDefaults.standard.string(forKey: "preferred.editor.path"),
               FileManager.default.fileExists(atPath: saved) {
                let url = URL(fileURLWithPath: saved)
                return editors.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL })
                    ?? ExternalAppInfo(name: url.deletingPathExtension().lastPathComponent, url: url, bundleIdentifier: Bundle(url: url)?.bundleIdentifier)
            }
            return editors.first
        }
        set {
            UserDefaults.standard.set(newValue?.url.path, forKey: "preferred.editor.path")
        }
    }
}

final class PaneTabButton: NSButton {
    var onClose: (() -> Void)? {
        didSet { updateCloseButtonVisibility() }
    }
    var onCloseOthers: (() -> Void)?
    var onCloseRight: (() -> Void)?
    var onDuplicate: (() -> Void)?
    var onNewTabRight: (() -> Void)?
    var onCopyPath: (() -> Void)?
    var targetDirectoryURL: URL?
    var onDropURLs: (([URL], URL, Bool) -> Void)?
    var preservesImageColor = false

    private let closeButton = NSButton()
    private var isDropTargeted = false {
        didSet { needsDisplay = true }
    }
    private var isHovered = false {
        didSet {
            updateCloseButtonVisibility()
            needsDisplay = true
        }
    }
    private var closeHovered = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupView()
    }

    convenience init(title: String, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
    }

    private func setupView() {
        isBordered = false
        bezelStyle = .inline
        setButtonType(.pushOnPushOff)
        wantsLayer = true
        layer?.cornerRadius = 6.5
        heightAnchor.constraint(equalToConstant: 24).isActive = true
        registerForDraggedTypes([.fileURL])

        let xImage = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭标签页")
        let config = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .bold)
        closeButton.image = xImage?.withSymbolConfiguration(config) ?? xImage
        closeButton.isBordered = false
        closeButton.bezelStyle = .inline
        closeButton.target = self
        closeButton.action = #selector(closeButtonClicked)
        closeButton.toolTip = "关闭此标签页 (⌘⌥W)"
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.wantsLayer = true
        closeButton.layer?.cornerRadius = 7
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.isHidden = true
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 15),
            closeButton.heightAnchor.constraint(equalToConstant: 15)
        ])
    }

    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        size.height = 24
        size.width += (onClose != nil) ? 26 : 14
        return size
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
        if let win = window {
            let loc = convert(win.mouseLocationOutsideOfEventStream, from: nil)
            isHovered = bounds.contains(loc)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let overClose = !closeButton.isHidden && closeButton.frame.insetBy(dx: -2, dy: -2).contains(pt)
        if closeHovered != overClose {
            closeHovered = overClose
            closeButton.layer?.backgroundColor = overClose
                ? NSColor.labelColor.withAlphaComponent(0.12).cgColor
                : NSColor.clear.cgColor
            closeButton.contentTintColor = overClose ? .labelColor : .secondaryLabelColor
        }
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        closeHovered = false
        closeButton.layer?.backgroundColor = NSColor.clear.cgColor
        closeButton.contentTintColor = .secondaryLabelColor
    }

    private func updateCloseButtonVisibility() {
        closeButton.isHidden = (onClose == nil) || !isHovered
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 1), xRadius: 6.5, yRadius: 6.5)
        if isDropTargeted {
            NSColor.controlAccentColor.withAlphaComponent(0.24).setFill()
            path.fill()
            NSColor.controlAccentColor.setStroke()
            path.lineWidth = 1.5
            path.stroke()
        } else if state == .on {
            NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
            path.fill()
            NSColor.controlAccentColor.withAlphaComponent(0.35).setStroke()
            path.lineWidth = 1
            path.stroke()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.09).setFill()
            path.fill()
        } else {
            NSColor.labelColor.withAlphaComponent(0.045).setFill()
            path.fill()
        }

        let iconRect = NSRect(x: 7, y: (bounds.height - 13) / 2, width: 13, height: 13)
        if let img = image {
            if preservesImageColor {
                img.draw(in: iconRect)
            } else {
                let tinted = img.copy() as? NSImage ?? img
                tinted.lockFocus()
                (state == .on ? NSColor.controlAccentColor : NSColor.secondaryLabelColor).set()
                NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
                tinted.unlockFocus()
                tinted.draw(in: iconRect)
            }
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespaces)
        let rightPad: CGFloat = (onClose != nil && isHovered) ? 23 : 9
        let textX: CGFloat = image != nil ? 23 : 8
        let textWidth = max(10, bounds.width - textX - rightPad)
        let pStyle = NSMutableParagraphStyle()
        pStyle.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: state == .on ? .semibold : .regular),
            .foregroundColor: state == .on ? NSColor.labelColor : NSColor.secondaryLabelColor,
            .paragraphStyle: pStyle
        ]
        let attrStr = NSAttributedString(string: cleanTitle, attributes: attrs)
        let textSize = attrStr.size()
        let textRect = NSRect(x: textX, y: (bounds.height - textSize.height) / 2, width: textWidth, height: textSize.height)
        attrStr.draw(in: textRect)
    }

    @objc private func closeButtonClicked() {
        onClose?()
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, let onClose {
            onClose()
            return
        }
        super.otherMouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let newRight = NSMenuItem(title: "在右侧新建标签页", action: #selector(newTabRightAction), keyEquivalent: "")
        newRight.target = self
        newRight.image = NSImage(systemSymbolName: "plus.square.on.square", accessibilityDescription: nil)
        menu.addItem(newRight)

        let duplicate = NSMenuItem(title: "复制此标签页", action: #selector(duplicateAction), keyEquivalent: "")
        duplicate.target = self
        duplicate.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        menu.addItem(duplicate)

        let copyPath = NSMenuItem(title: "拷贝标签页路径", action: #selector(copyPathAction), keyEquivalent: "")
        copyPath.target = self
        copyPath.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        menu.addItem(copyPath)

        menu.addItem(.separator())

        let close = NSMenuItem(title: "关闭此标签页", action: #selector(closeTab), keyEquivalent: "")
        close.target = self
        close.isEnabled = onClose != nil
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        menu.addItem(close)

        let closeOthers = NSMenuItem(title: "关闭其他标签页", action: #selector(closeOthersAction), keyEquivalent: "")
        closeOthers.target = self
        closeOthers.isEnabled = onCloseOthers != nil
        menu.addItem(closeOthers)

        let closeRight = NSMenuItem(title: "关闭右侧标签页", action: #selector(closeRightAction), keyEquivalent: "")
        closeRight.target = self
        closeRight.isEnabled = onCloseRight != nil
        menu.addItem(closeRight)

        return menu
    }
    @objc private func closeTab() { onClose?() }
    @objc private func closeOthersAction() { onCloseOthers?() }
    @objc private func closeRightAction() { onCloseRight?() }
    @objc private func duplicateAction() { onDuplicate?() }
    @objc private func newTabRightAction() { onNewTabRight?() }
    @objc private func copyPathAction() { onCopyPath?() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let targetDirectoryURL, onDropURLs != nil else { return [] }
        let op = DropPolicy.operation(sender, destination: targetDirectoryURL)
        isDropTargeted = !op.isEmpty
        return op
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let targetDirectoryURL, onDropURLs != nil else {
            isDropTargeted = false
            return []
        }
        let op = DropPolicy.operation(sender, destination: targetDirectoryURL)
        isDropTargeted = !op.isEmpty
        return op
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDropTargeted = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDropTargeted = false
        guard let targetDirectoryURL, let onDropURLs else { return false }
        let urls = DropPolicy.fileURLs(sender)
        let op = DropPolicy.operation(sender, destination: targetDirectoryURL)
        guard !urls.isEmpty, !op.isEmpty else { return false }
        onDropURLs(urls, targetDirectoryURL, op == .move)
        return true
    }
}

/// System icons are fetched asynchronously and cached for applications, packages, folders, and files.
final class AppIconCache {
    static let shared = AppIconCache()
    private let cache = NSCache<NSString, NSImage>()
    private let queue = DispatchQueue(label: "local.paneflow.app-icons", qos: .userInitiated)
    private let lock = NSLock()
    private var pending = Set<String>()
    private var callbacks: [String: [(NSImage) -> Void]] = [:]

    private func cacheKey(for url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func isApplicationBundle(_ url: URL) -> Bool {
        if url.pathExtension.lowercased() == "app" { return true }
        let resolved = url.resolvingSymlinksInPath()
        return resolved.pathExtension.lowercased() == "app"
    }

    func cachedIcon(for url: URL) -> NSImage? {
        cache.object(forKey: cacheKey(for: url) as NSString) ?? cache.object(forKey: url.standardizedFileURL.path as NSString)
    }

    func iconImmediate(for url: URL) -> NSImage {
        if let cached = cachedIcon(for: url) { return cached }
        let key = cacheKey(for: url)
        let path = FileManager.default.fileExists(atPath: key) ? key : url.path
        let icon = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(icon, forKey: key as NSString)
        cache.setObject(icon, forKey: url.standardizedFileURL.path as NSString)
        return icon
    }

    func request(_ url: URL, completion: @escaping (NSImage) -> Void) {
        let key = cacheKey(for: url)
        if let image = cachedIcon(for: url) {
            completion(image)
            return
        }
        lock.lock()
        callbacks[key, default: []].append(completion)
        let shouldStart = pending.insert(key).inserted
        lock.unlock()
        guard shouldStart else { return }
        let fallbackPath = url.standardizedFileURL.path
        queue.async { [weak self] in
            let resolvedPath = FileManager.default.fileExists(atPath: key) ? key : fallbackPath
            let icon = NSWorkspace.shared.icon(forFile: resolvedPath)
            DispatchQueue.main.async {
                guard let self else { return }
                self.cache.setObject(icon, forKey: key as NSString)
                self.cache.setObject(icon, forKey: fallbackPath as NSString)
                self.lock.lock()
                self.pending.remove(key)
                let subscribers = self.callbacks.removeValue(forKey: key) ?? []
                self.lock.unlock()
                subscribers.forEach { $0(icon) }
            }
        }
    }
}

final class WorkspaceTabButton: NSButton {
    var onClose: (() -> Void)? {
        didSet { updateCloseButtonVisibility() }
    }
    var onCloseOthers: (() -> Void)?
    var onRename: (() -> Void)?
    var onDuplicate: (() -> Void)?
    var onNewWorkspace: (() -> Void)?
    var onBuildDefaultLayoutSubmenu: (() -> NSMenu)?

    let closeButton = NSButton()
    private var isHovered = false {
        didSet {
            updateCloseButtonVisibility()
            needsDisplay = true
        }
    }
    private var closeHovered = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupButton()
    }
    required init?(coder: NSCoder) { fatalError() }

    convenience init(title: String, target: AnyObject?, action: Selector?) {
        self.init(frame: NSRect(x: 0, y: 0, width: 110, height: 26))
        self.title = title
        self.target = target
        self.action = action
    }

    private func setupButton() {
        isBordered = false
        bezelStyle = .inline
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = 7
        font = .systemFont(ofSize: 12, weight: .medium)

        let closeCfg = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .bold)
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭工作区")?.withSymbolConfiguration(closeCfg)
        closeButton.isBordered = false
        closeButton.bezelStyle = .inline
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closeWorkspace)
        closeButton.toolTip = "关闭工作区"
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.wantsLayer = true
        closeButton.layer?.cornerRadius = 7.5
        closeButton.isHidden = true
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 92),
            widthAnchor.constraint(lessThanOrEqualToConstant: 196),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 15),
            closeButton.heightAnchor.constraint(equalToConstant: 15)
        ])
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        let extraRight: CGFloat = onClose != nil ? 22 : 10
        return NSSize(width: min(max(base.width + extraRight + 8, 92), 196), height: 26)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let overClose = !closeButton.isHidden && closeButton.frame.insetBy(dx: -2, dy: -2).contains(pt)
        if closeHovered != overClose {
            closeHovered = overClose
            closeButton.layer?.backgroundColor = overClose
                ? (state == .on ? NSColor.white.withAlphaComponent(0.22).cgColor : NSColor.labelColor.withAlphaComponent(0.14).cgColor)
                : NSColor.clear.cgColor
            closeButton.contentTintColor = state == .on ? .white : (overClose ? .labelColor : .secondaryLabelColor)
        }
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        closeHovered = false
        closeButton.layer?.backgroundColor = NSColor.clear.cgColor
        closeButton.contentTintColor = state == .on ? .white.withAlphaComponent(0.9) : .secondaryLabelColor
    }

    private func updateCloseButtonVisibility() {
        closeButton.isHidden = (onClose == nil) || !isHovered
        closeButton.contentTintColor = state == .on ? .white.withAlphaComponent(0.9) : .secondaryLabelColor
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 1), xRadius: 7, yRadius: 7)
        if state == .on {
            NSColor.controlAccentColor.setFill()
            path.fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.10).setFill()
            path.fill()
        } else {
            NSColor.labelColor.withAlphaComponent(0.05).setFill()
            path.fill()
        }

        let iconRect = NSRect(x: 8, y: (bounds.height - 13) / 2, width: 13, height: 13)
        if let img = image {
            let tinted = img.copy() as? NSImage ?? img
            tinted.lockFocus()
            (state == .on ? NSColor.white : NSColor.secondaryLabelColor).set()
            NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
            tinted.unlockFocus()
            tinted.draw(in: iconRect)
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespaces)
        let rightPad: CGFloat = (onClose != nil && isHovered) ? 23 : 10
        let textX: CGFloat = image != nil ? 25 : 9
        let textWidth = max(10, bounds.width - textX - rightPad)
        let pStyle = NSMutableParagraphStyle()
        pStyle.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: state == .on ? .semibold : .medium),
            .foregroundColor: state == .on ? NSColor.white : NSColor.labelColor,
            .paragraphStyle: pStyle
        ]
        let attrStr = NSAttributedString(string: cleanTitle, attributes: attrs)
        let textSize = attrStr.size()
        let textRect = NSRect(x: textX, y: (bounds.height - textSize.height) / 2, width: textWidth, height: textSize.height)
        attrStr.draw(in: textRect)
    }

    override func mouseDown(with event: NSEvent) {
        if onClose != nil && !closeButton.isHidden {
            let pt = convert(event.locationInWindow, from: nil)
            if closeButton.frame.insetBy(dx: -2, dy: -2).contains(pt) {
                onClose?()
                return
            }
        }
        if event.clickCount == 2, let onRename {
            onRename()
            return
        }
        super.mouseDown(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, let onClose {
            onClose()
            return
        }
        super.otherMouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let add = NSMenuItem(title: "新建工作区", action: #selector(newWorkspaceAction), keyEquivalent: "")
        add.target = self
        add.image = NSImage(systemSymbolName: "plus.rectangle.on.rectangle", accessibilityDescription: nil)
        menu.addItem(add)

        if let submenu = onBuildDefaultLayoutSubmenu?() {
            let defaultLayoutItem = NSMenuItem(title: "新建工作区默认布局", action: nil, keyEquivalent: "")
            defaultLayoutItem.image = NSImage(systemSymbolName: "rectangle.grid.2x2", accessibilityDescription: nil)
            defaultLayoutItem.submenu = submenu
            menu.addItem(defaultLayoutItem)
        }

        let duplicate = NSMenuItem(title: "复制此工作区", action: #selector(duplicateWorkspace), keyEquivalent: "")
        duplicate.target = self
        duplicate.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        menu.addItem(duplicate)

        let rename = NSMenuItem(title: "重命名工作区…", action: #selector(renameWorkspace), keyEquivalent: "")
        rename.target = self
        rename.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
        menu.addItem(rename)

        menu.addItem(.separator())

        let close = NSMenuItem(title: "关闭工作区", action: #selector(closeWorkspace), keyEquivalent: "")
        close.target = self
        close.isEnabled = onClose != nil
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        menu.addItem(close)

        let closeOthers = NSMenuItem(title: "关闭其他工作区", action: #selector(closeOthersWorkspace), keyEquivalent: "")
        closeOthers.target = self
        closeOthers.isEnabled = onCloseOthers != nil
        menu.addItem(closeOthers)

        return menu
    }
    @objc private func closeWorkspace() { onClose?() }
    @objc private func closeOthersWorkspace() { onCloseOthers?() }
    @objc private func renameWorkspace() { onRename?() }
    @objc private func duplicateWorkspace() { onDuplicate?() }
    @objc private func newWorkspaceAction() { onNewWorkspace?() }
}

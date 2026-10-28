import Foundation

public struct FileEntry: Identifiable, Hashable, Sendable {
    public let url: URL
    public var id: URL { url }
    public let name: String
    public let isDirectory: Bool
    public let isPackage: Bool
    public let isSymbolicLink: Bool
    public let size: Int64
    public let modified: Date?
    public let tags: [String]

    public init(url: URL, name: String, isDirectory: Bool, isPackage: Bool = false,
                isSymbolicLink: Bool = false, size: Int64 = 0, modified: Date? = nil, tags: [String] = []) {
        self.url = url; self.name = name; self.isDirectory = isDirectory
        self.isPackage = isPackage; self.isSymbolicLink = isSymbolicLink
        self.size = size; self.modified = modified; self.tags = tags
    }

    public static let resourceKeys: Set<URLResourceKey> = [.nameKey, .isDirectoryKey, .isPackageKey,
        .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .tagNamesKey]

    public static func read(_ url: URL) throws -> FileEntry {
        let values = try url.resourceValues(forKeys: resourceKeys)
        return FileEntry(url: url, name: values.name ?? url.lastPathComponent,
                         isDirectory: values.isDirectory ?? false, isPackage: values.isPackage ?? false,
                         isSymbolicLink: values.isSymbolicLink ?? false, size: Int64(values.fileSize ?? 0),
                         modified: values.contentModificationDate, tags: values.tagNames ?? [])
    }
}

public enum FileSort: String, CaseIterable, Codable, Sendable {
    case name, modified, size, kind
}

public enum DirectoryScanner {
    /// Enumerates one level only. No recursive size calculation, thumbnails, or network probes.
    public static func scan(_ url: URL, showHidden: Bool = false, sort: FileSort = .name,
                            ascending: Bool = true) async throws -> [FileEntry] {
        let worker = Task.detached(priority: .userInitiated) { () throws -> [FileEntry] in
            try Task.checkCancellation()
            let options: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
            let urls = try FileManager.default.contentsOfDirectory(at: url,
                  includingPropertiesForKeys: Array(FileEntry.resourceKeys), options: options)
            var entries: [FileEntry] = []
            entries.reserveCapacity(urls.count)
            for child in urls {
                try Task.checkCancellation()
                // A file can disappear between directory enumeration and metadata read.
                if let entry = try? FileEntry.read(child) { entries.append(entry) }
            }
            try Task.checkCancellation()
            let result = sorted(entries, by: sort, ascending: ascending)
            try Task.checkCancellation()
            return result
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value },
                                                     onCancel: { worker.cancel() })
    }

    public static func sorted(_ entries: [FileEntry], by sort: FileSort, ascending: Bool = true) -> [FileEntry] {
        entries.sorted { lhs, rhs in
            let leftFolder = lhs.isDirectory && !lhs.isPackage
            let rightFolder = rhs.isDirectory && !rhs.isPackage
            if leftFolder != rightFolder { return leftFolder }
            let comparison: ComparisonResult
            switch sort {
            case .name: comparison = lhs.name.localizedStandardCompare(rhs.name)
            case .modified:
                let l = lhs.modified ?? .distantPast, r = rhs.modified ?? .distantPast
                comparison = l == r ? lhs.name.localizedStandardCompare(rhs.name) : (l < r ? .orderedAscending : .orderedDescending)
            case .size:
                comparison = lhs.size == rhs.size ? lhs.name.localizedStandardCompare(rhs.name) : (lhs.size < rhs.size ? .orderedAscending : .orderedDescending)
            case .kind:
                let ext = lhs.url.pathExtension.localizedStandardCompare(rhs.url.pathExtension)
                comparison = ext == .orderedSame ? lhs.name.localizedStandardCompare(rhs.name) : ext
            }
            return ascending ? comparison == .orderedAscending : comparison == .orderedDescending
        }
    }
}

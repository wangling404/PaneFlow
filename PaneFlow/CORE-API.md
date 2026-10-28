# PaneFlowCore API

Swift 5 language, macOS 13+. All public types live in `PaneFlowCore`.

* `FileEntry`: `Identifiable` (`id: URL`), `Hashable`, `Sendable`. Fields: `url`, `name`, `isDirectory`, `isPackage`, `isSymbolicLink`, `size: Int64`, `modified: Date?`, `tags: [String]`. `try FileEntry.read(url)` reads resource metadata.
* `try await DirectoryScanner.scan(url, showHidden: false, sort: .name, ascending: true)` returns one directory level. Directory and URL metadata enumeration and sorting run in a detached worker; caller cancellation propagates. It skips items that disappear or whose individual metadata cannot be read. Directory-level access failures throw. It does not load icons or thumbnails, compute recursive folder sizes, or run remote probes. Check the caller's generation token before applying a result after navigation.
* `FileSort: String, CaseIterable, Codable`: `.name`, `.modified`, `.size`, `.kind`. `DirectoryScanner.sorted(entries, by: sort, ascending: true)` keeps real folders before ordinary items and uses Finder-like numeric name ordering.
* `try DirectoryWatcher(url: url) { ... }` watches that folder only, coalesces changes for 150 ms and calls back on the main queue. Retain it for the visible pane. `cancel()` closes the descriptor asynchronously through DispatchSource; deinit cancels as well. This is not recursive watching.

Synchronous file mutations below are intended for a background worker. They do not silently overwrite existing destinations and return the resulting URL. The caller owns task UX, operation history and undo. FileManager copying/moving itself is not cancellable or transactional.

The current main app has no in-flight cancellation control for basic file tasks. Background execution is not immediate cancellation; partial batch completion or a partially written destination after an I/O failure must be handled explicitly by the caller.

```swift
try FileOperations.copy(sourceURL, to: destinationDirectory)
try FileOperations.move(sourceURL, to: destinationDirectory)
try FileOperations.duplicate(sourceURL)
try FileOperations.rename(sourceURL, to: "new.txt")
try FileOperations.createFolder(in: directoryURL, name: "新建文件夹")
try FileOperations.createFile(in: directoryURL, name: "新建文本.txt")
try FileOperations.trash(sourceURL) // system Trash only; no permanent-delete API
try FileOperations.setTags(["工作"], for: sourceURL)
```

`trash` returns the system-provided Trash URL for undo. In the exceptional case where macOS moved the file but did not return its Trash location, it throws an explicit message saying the file has already been trashed and must be restored manually. It never fabricates an undo URL.

`FileOperations.batchRenamePlan(urls, find: "old", replace: "new", prefix: "", suffix: "")` validates each name, rejects duplicate targets (case folded), and returns `[RenameItem]` containing `source` and `destination`. Prefix/suffix apply to the entire name, including extension. Show these rows in a preview before `try FileOperations.applyRename(plan)`. Destination collisions are rejected; swaps and case-only renames on case-insensitive volumes are conservatively rejected. On an execution failure it attempts to roll back completed steps and includes any rollback failures in the thrown message.

`try await FileOperations.sha256(fileURL)` streams 1 MiB chunks on a utility task and supports cancellation. `try await FileOperations.createZIP(urls, at: newArchiveURL)` stages copies in a private temporary folder, uses system `/usr/bin/ditto`, and moves the finished ZIP to the requested absent path. Cancellation terminates the owned ditto process. Temporary staging consumes additional disk space; extraction and encrypted archives are not implemented.

Cancellation is cooperative: directory enumeration, sorting, an individual file read, and a FileManager staging copy must return before cancellation can be observed. ZIP checks between staged sources and during ditto execution; it cannot interrupt a single staging copy. Copies and ZIP preserve symbolic links rather than expanding their targets. Different selected sources with identical leaf names are rejected during ZIP staging without publishing an archive.

The core does not elevate permissions, follow protected-folder workarounds, implement cloud-provider authentication, replace Finder, or modify application defaults.

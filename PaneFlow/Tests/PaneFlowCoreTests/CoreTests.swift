import XCTest
@testable import PaneFlowCore

final class CoreTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("PaneFlow-Test-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }
    @discardableResult private func file(_ name: String, contents: String = "test") throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }
    func testScannerHiddenNumericOrderingAndFoldersFirst() async throws {
        try file("file10.txt"); try file("file2.txt"); try file(".secret")
        try FileOperations.createFolder(in: root, name: "z-folder")
        let visible = try await DirectoryScanner.scan(root)
        XCTAssertEqual(visible.map(\.name), ["z-folder", "file2.txt", "file10.txt"])
        XCTAssertEqual(visible.last?.size, 4)
        let all = try await DirectoryScanner.scan(root, showHidden: true)
        XCTAssertEqual(all.count, 4)
        let children = try await DirectoryScanner.scan(root.appendingPathComponent("z-folder"))
        XCTAssertTrue(children.isEmpty)
    }
    func testScannerAccessErrorsAreNotEmptySuccess() async throws {
        do {
            _ = try await DirectoryScanner.scan(root.appendingPathComponent("missing"))
            XCTFail("Missing directories must fail")
        } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }
    func testCopyMoveNeverOverwriteAndPreserveSource() throws {
        let a = try file("a.txt", contents: "first")
        let dest = try FileOperations.createFolder(in: root, name: "dest")
        let copied = try FileOperations.copy(a, to: dest)
        try Data("second".utf8).write(to: a)
        XCTAssertThrowsError(try FileOperations.copy(a, to: dest))
        XCTAssertThrowsError(try FileOperations.move(a, to: dest))
        XCTAssertEqual(try String(contentsOf: copied), "first")
        XCTAssertEqual(try String(contentsOf: a), "second")
        let movedDirectory = try FileOperations.createFolder(in: root, name: "moved")
        let moved = try FileOperations.move(a, to: movedDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        XCTAssertEqual(try String(contentsOf: moved), "second")
    }
    func testRejectDirectoryCopyIntoDescendantIncludingSymlinkAlias() throws {
        let source = try FileOperations.createFolder(in: root, name: "source")
        let child = try FileOperations.createFolder(in: source, name: "child")
        XCTAssertThrowsError(try FileOperations.copy(source, to: child))
        XCTAssertThrowsError(try FileOperations.move(source, to: child))
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: child)
        XCTAssertThrowsError(try FileOperations.copy(source, to: alias))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
    func testDanglingDestinationSymlinkIsCollision() throws {
        let source = try file("a.txt")
        let dest = try FileOperations.createFolder(in: root, name: "dest")
        let link = dest.appendingPathComponent("a.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("absent"))
        XCTAssertThrowsError(try FileOperations.copy(source, to: dest))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), root.appendingPathComponent("absent").path)
    }
    func testDuplicateChoosesFreshNameAndKeepsExtension() throws {
        let original = try file("a.txt", contents: "payload")
        let first = try FileOperations.duplicate(original)
        let second = try FileOperations.duplicate(original)
        XCTAssertEqual(first.lastPathComponent, "a 副本.txt")
        XCTAssertEqual(second.lastPathComponent, "a 副本 2.txt")
        XCTAssertEqual(try Data(contentsOf: second), Data("payload".utf8))
    }
    func testCreateAndRenameRejectInvalidNamesAndCollisions() throws {
        for name in ["", ".", "..", "../escape", "a/b", "a:b", "a\0b"] {
            XCTAssertThrowsError(try FileOperations.createFile(in: root, name: name))
        }
        let original = try file("a.txt", contents: "a")
        let existing = try file("b.txt", contents: "b")
        XCTAssertThrowsError(try FileOperations.rename(original, to: "b.txt"))
        XCTAssertThrowsError(try FileOperations.createFile(in: root, name: "b.txt"))
        XCTAssertEqual(try String(contentsOf: existing), "b")
        let renamed = try FileOperations.rename(original, to: "renamed.txt")
        XCTAssertEqual(try String(contentsOf: renamed), "a")
    }
    func testBatchRenamePreviewsAndRejectsConflictWithoutChanges() throws {
        let a = try file("old-a.txt"), b = try file("old-b.txt")
        let plan = try FileOperations.batchRenamePlan([a, b], find: "old-", replace: "new-")
        XCTAssertEqual(plan.map { $0.destination.lastPathComponent }, ["new-a.txt", "new-b.txt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path))
        try file("new-b.txt", contents: "existing")
        XCTAssertThrowsError(try FileOperations.applyRename(plan))
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan[0].destination.path))
    }
    func testBatchRenameCompletesAndRejectsDuplicateTargets() throws {
        let a = try file("a.txt"), b = try file("b.txt")
        let duplicate = [RenameItem(source: a, destination: root.appendingPathComponent("same.txt")),
                         RenameItem(source: b, destination: root.appendingPathComponent("SAME.txt"))]
        XCTAssertThrowsError(try FileOperations.applyRename(duplicate))
        let plan = try FileOperations.batchRenamePlan([a, b], prefix: "done-")
        try FileOperations.applyRename(plan)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("done-a.txt").path))
    }
    func testSHA256KnownVector() async throws {
        let source = try file("abc.txt", contents: "abc")
        let hash = try await FileOperations.sha256(source)
        XCTAssertEqual(hash, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
    func testTagsRoundTrip() throws {
        let source = try file("tagged.txt")
        try FileOperations.setTags(["工作", "待办", "工作"], for: source)
        let values = try source.resourceValues(forKeys: [.tagNamesKey])
        XCTAssertEqual(Set(values.tagNames ?? []), Set(["工作", "待办"]))
        try FileOperations.setTags([], for: source)
        XCTAssertTrue(try source.resourceValues(forKeys: [.tagNamesKey]).tagNames?.isEmpty ?? true)
    }
    func testZIPContainsSelectedFilesAndRefusesOverwrite() async throws {
        let a = try file("a.txt", contents: "alpha"), b = try file("b.txt", contents: "beta")
        let archive = root.appendingPathComponent("result.zip")
        try await FileOperations.createZIP([a, b], at: archive)
        let destination = try FileOperations.createFolder(in: root, name: "unpacked")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, destination.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("a.txt")), "alpha")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("b.txt")), "beta")
        let before = try Data(contentsOf: archive)
        do { try await FileOperations.createZIP([a], at: archive); XCTFail("Must refuse overwrite") }
        catch { XCTAssertEqual(try Data(contentsOf: archive), before) }
    }
    func testWatcherReceivesDirectoryChange() throws {
        let changed = expectation(description: "directory change")
        changed.assertForOverFulfill = false
        let watcher = try DirectoryWatcher(url: root) { changed.fulfill() }
        try file("new.txt")
        wait(for: [changed], timeout: 3)
        watcher.cancel()
    }
    func testLargeDirectoryScanAndCancellation() async throws {
        for index in 0..<5000 { try file("entry\(index).txt", contents: "") }
        let start = Date()
        let entries = try await DirectoryScanner.scan(root)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(entries.count, 5000)
        XCTAssertEqual(entries.first?.name, "entry0.txt")
        XCTAssertEqual(entries.last?.name, "entry4999.txt")
        print("BENCHMARK local temporary APFS directory: 5000 empty files, scan+metadata+sort \(String(format: "%.3f", elapsed)) s. Warm-cache single sample.")
        let task = Task { try await DirectoryScanner.scan(root) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled scan must throw") }
        catch is CancellationError { }
    }
    func testBatchFailureRollsBackCompletedSteps() throws {
        let a = try file("a.txt")
        let missing = root.appendingPathComponent("missing.txt")
        let plan = [RenameItem(source: a, destination: root.appendingPathComponent("renamed.txt")),
                    RenameItem(source: missing, destination: root.appendingPathComponent("renamed-missing.txt"))]
        XCTAssertThrowsError(try FileOperations.applyRename(plan))
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan[0].destination.path))
    }
    func testApplicationPackageCopiesContentsAndDuplicatesExtension() throws {
        let bundle = try FileOperations.createFolder(in: root, name: "Example.app")
        let contents = try FileOperations.createFolder(in: bundle, name: "Contents")
        let executable = contents.appendingPathComponent("sample")
        try Data("bundle payload".utf8).write(to: executable)
        let destination = try FileOperations.createFolder(in: root, name: "dest")
        let copied = try FileOperations.copy(bundle, to: destination)
        XCTAssertEqual(try String(contentsOf: copied.appendingPathComponent("Contents/sample")), "bundle payload")
        let duplicate = try FileOperations.duplicate(bundle)
        XCTAssertEqual(duplicate.pathExtension, "app")
        XCTAssertEqual(try String(contentsOf: duplicate.appendingPathComponent("Contents/sample")), "bundle payload")
        XCTAssertThrowsError(try FileOperations.copy(bundle, to: contents))
    }
    func testDirectorySymlinkCopyAndZIPPreserveLink() async throws {
        let target = try FileOperations.createFolder(in: root, name: "outside-payload")
        try Data("must remain in target".utf8).write(to: target.appendingPathComponent("secret.txt"))
        let link = root.appendingPathComponent("selected-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let destination = try FileOperations.createFolder(in: root, name: "dest")
        let copied = try FileOperations.copy(link, to: destination)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: copied.path), target.path)
        let archive = root.appendingPathComponent("links.zip")
        try await FileOperations.createZIP([link], at: archive)
        let unpacked = try FileOperations.createFolder(in: root, name: "unpacked")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, unpacked.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: unpacked.appendingPathComponent("selected-link").path), target.path)
    }
    func testZIPRejectsDuplicateLeafNamesWithoutPublishingPartialArchive() async throws {
        let left = try FileOperations.createFolder(in: root, name: "left")
        let right = try FileOperations.createFolder(in: root, name: "right")
        let a = left.appendingPathComponent("same.txt"), b = right.appendingPathComponent("same.txt")
        try Data("a".utf8).write(to: a); try Data("b".utf8).write(to: b)
        let archive = root.appendingPathComponent("collision.zip")
        do { try await FileOperations.createZIP([a, b], at: archive); XCTFail("Must reject duplicate leaf names") }
        catch { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertEqual(try String(contentsOf: a), "a")
        XCTAssertEqual(try String(contentsOf: b), "b")
    }
    func testCancelledZIPDoesNotPublishArchive() async throws {
        let source = try file("a.txt")
        let archive = root.appendingPathComponent("cancelled.zip")
        let task = Task { try await FileOperations.createZIP([source], at: archive) }
        task.cancel()
        do { try await task.value; XCTFail("Cancelled task must throw") }
        catch is CancellationError { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertEqual(try String(contentsOf: source), "test")
    }
}

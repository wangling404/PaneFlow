import XCTest
@testable import PaneFlowCore

final class FileSafetyTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("PaneFlow-Safety-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { if let root { try FileManager.default.removeItem(at: root) } }
    private func file(_ name: String, _ text: String = "original") throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: url); return url
    }
    private func names() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: root.path)) }

    func testSingleCaseOnlyRenameKeepsContentsAndExactSpelling() throws {
        let source = try file("readme.txt", "payload")
        let result = try FileOperations.rename(source, to: "README.txt")
        XCTAssertEqual(try String(contentsOf: result), "payload")
        XCTAssertTrue(try names().contains("README.txt"))
        XCTAssertFalse(try names().contains("readme.txt"))
        XCTAssertFalse(try names().contains(where: { $0.hasPrefix(".PaneFlow-rename-") }))
    }
    func testBatchCaseOnlyRenameAndRollbackRestoreExactSpelling() throws {
        let alpha = try file("alpha.txt"), beta = try file("beta.txt")
        let plan = [RenameItem(source: alpha, destination: root.appendingPathComponent("ALPHA.txt")),
                    RenameItem(source: beta, destination: root.appendingPathComponent("BETA.txt"))]
        try FileOperations.applyRename(plan)
        XCTAssertTrue(try names().isSuperset(of: ["ALPHA.txt", "BETA.txt"]))
        let failed = [RenameItem(source: root.appendingPathComponent("ALPHA.txt"), destination: alpha),
                      RenameItem(source: root.appendingPathComponent("missing.txt"), destination: root.appendingPathComponent("missing-new.txt"))]
        XCTAssertThrowsError(try FileOperations.applyRename(failed))
        XCTAssertTrue(try names().contains("ALPHA.txt"))
        XCTAssertFalse(try names().contains("alpha.txt"))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("ALPHA.txt")), "original")
    }
    func testHardLinkIsARealDestinationCollision() throws {
        let source = try file("source.txt")
        let link = root.appendingPathComponent("different-name.txt")
        try FileManager.default.linkItem(at: source, to: link)
        let identity = try FileIdentity(at: source)
        XCTAssertTrue(identity.matches(link), "Precondition: the two directory entries share one object")
        XCTAssertThrowsError(try FileOperations.rename(source, to: link.lastPathComponent))
        XCTAssertTrue(try names().isSuperset(of: [source.lastPathComponent, link.lastPathComponent]))
    }
    func testLongChineseNamesAcceptedWhenTheFilesystemAcceptsThem() throws {
        let name = String(repeating: "中", count: 100) + ".txt"
        let baseline = root.appendingPathComponent("baseline", isDirectory: true)
        try FileManager.default.createDirectory(at: baseline, withIntermediateDirectories: true)
        try Data("filesystem accepts this name".utf8).write(to: baseline.appendingPathComponent(name))
        let created = try FileOperations.createFile(in: root, name: name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.path))
        let renamed = try FileOperations.rename(created, to: String(repeating: "文", count: 100) + ".md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed.path))
        let folder = try FileOperations.createFolder(in: root, name: String(repeating: "夹", count: 100))
        XCTAssertTrue(try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
    }
    func testFilesystemNameLimitDoesNotDamageExistingSource() throws {
        let source = try file("keep.txt", "keep payload")
        XCTAssertThrowsError(try FileOperations.rename(source, to: String(repeating: "a", count: 400)))
        XCTAssertEqual(try String(contentsOf: source), "keep payload")
    }
    func testIdentitySurvivesContentsAndDirectoryChanges() throws {
        let source = try file("editable.txt")
        let identity = try FileIdentity(at: source)
        try Data("edited but still the same file".utf8).write(to: source)
        XCTAssertTrue(identity.matches(source))
        let directory = root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let folderIdentity = try FileIdentity(at: directory)
        try Data("new child".utf8).write(to: directory.appendingPathComponent("child.txt"))
        XCTAssertTrue(folderIdentity.matches(directory))
    }
    func testUndoRefusesAReplacementAndCannotLearnItsIdentityOnRetry() throws {
        let original = try file("source.txt")
        let moved = try FileOperations.rename(original, to: "moved.txt")
        let undo = FileUndoItem(current: moved, original: original)
        try FileManager.default.removeItem(at: moved)
        try Data("unrelated replacement".utf8).write(to: moved)
        for _ in 0..<2 { XCTAssertThrowsError(try undo.restore()) }
        XCTAssertEqual(try String(contentsOf: moved), "unrelated replacement")
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
    }
    func testMissingIdentityFailsClosedIfAFileLaterAppears() throws {
        let missing = root.appendingPathComponent("later.txt")
        let original = root.appendingPathComponent("original.txt")
        let undo = FileUndoItem(current: missing, original: original)
        try Data("new file".utf8).write(to: missing)
        XCTAssertThrowsError(try undo.restore())
        XCTAssertTrue(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
    }
    func testUndoPreservesEditsAndDoesNotOverwriteAnOriginalPathCollision() throws {
        let original = try file("source.txt")
        let moved = try FileOperations.rename(original, to: "moved.txt")
        let undo = FileUndoItem(current: moved, original: original)
        try Data("edits".utf8).write(to: moved)
        try Data("collision".utf8).write(to: original)
        XCTAssertThrowsError(try undo.restore())
        XCTAssertEqual(try String(contentsOf: original), "collision")
        try FileManager.default.removeItem(at: original)
        try undo.restore()
        XCTAssertEqual(try String(contentsOf: original), "edits")
    }
    func testUndoCaseOnlyRenameRestoresExactOriginalSpelling() throws {
        let original = try file("readme.txt")
        let moved = try FileOperations.rename(original, to: "README.txt")
        try FileUndoItem(current: moved, original: original).restore()
        XCTAssertTrue(try names().contains("readme.txt"))
        XCTAssertFalse(try names().contains("README.txt"))
    }
    func testIdentityTracksTheSymlinkRatherThanItsTarget() throws {
        let target = try file("target.txt")
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let identity = try FileIdentity(at: link)
        XCTAssertTrue(identity.matches(link))
        XCTAssertFalse(identity.matches(target))
        try FileManager.default.removeItem(at: target)
        XCTAssertTrue(identity.matches(link), "A dangling link is still the same link object")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("other"))
        XCTAssertFalse(identity.matches(link))
    }
    func testUndoDirectoryAllowsNewChildrenAndCapturedObjectsRelease() throws {
        let original = root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        let moved = try FileOperations.rename(original, to: "moved-folder")
        weak var identity: FileIdentity?
        do {
            let undo = FileUndoItem(current: moved, original: original)
            identity = undo.identity
            try Data("new child".utf8).write(to: moved.appendingPathComponent("child.txt"))
            try undo.restore()
            XCTAssertEqual(try String(contentsOf: original.appendingPathComponent("child.txt")), "new child")
        }
        XCTAssertNil(identity, "Releasing an undo item must release its pinned descriptor owner")
    }
    func testTaskCaptureDoesNotLearnAReplacementAtBatchCompletion() throws {
        let source = try file("batch-source.txt")
        let capture = FileUndoCapture()
        let moved = try FileUndoRecording.$capture.withValue(capture) {
            try FileOperations.rename(source, to: "batch-moved.txt")
        }
        try FileManager.default.removeItem(at: moved)
        try Data("replacement during batch".utf8).write(to: moved)
        let recorded = try XCTUnwrap(capture.recorded(current: moved, original: source))
        XCTAssertThrowsError(try recorded.restore())
        XCTAssertEqual(try String(contentsOf: moved), "replacement during batch")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }
    func testCaptureBudgetReleasesPinnedObjectsInsteadOfGrowingWithoutBound() throws {
        let capture = FileUndoCapture()
        let source = try file("budget-source.txt")
        let firstDestination = root.appendingPathComponent("budget-destination-0.txt")
        try FileManager.default.copyItem(at: source, to: firstDestination)
        capture.record(current: firstDestination, original: source)
        weak var firstIdentity = capture.recorded(current: firstDestination, original: source)?.identity
        XCTAssertNotNil(firstIdentity)
        for index in 1...FileUndoCapture.maximumItems {
            let destination = root.appendingPathComponent("budget-destination-\(index).txt")
            try FileManager.default.copyItem(at: source, to: destination)
            capture.record(current: destination, original: source)
        }
        XCTAssertNil(firstIdentity, "Oversized tasks release pins rather than consuming the app's descriptor table")
        XCTAssertNil(capture.recorded(current: firstDestination, original: source))
    }
}

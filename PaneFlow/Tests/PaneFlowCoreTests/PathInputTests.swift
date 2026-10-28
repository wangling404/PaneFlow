import XCTest
@testable import PaneFlowCore

final class PathInputTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("PaneFlow-PathInput-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func directory(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func resolved(_ input: String) -> URL? {
        PathInput.existingURL(from: input, relativeTo: root)?.resolvingSymlinksInPath().standardizedFileURL
    }

    private func canonical(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }

    func testPlainAbsoluteAndRelativePathsWithUnicodeAndSpaces() throws {
        let destination = try directory("中文 work folder")
        XCTAssertEqual(resolved(destination.path), canonical(destination))
        XCTAssertEqual(resolved(destination.lastPathComponent), canonical(destination))
        XCTAssertEqual(resolved("./" + destination.lastPathComponent), canonical(destination))
    }

    func testQuotedAndLegacyTagPathsCanBeCombined() throws {
        let destination = try directory("中文 work")
        for input in [
            "\"" + destination.path + "\"",
            "'" + destination.path + "'",
            "「" + destination.path + "」",
            "标签：笔记 · " + destination.path,
            "标签:笔记 · \"" + destination.path + "\"",
            "标签：笔记 · '" + destination.path + "'",
            "\"标签：笔记 · " + destination.path + "\""
        ] {
            XCTAssertEqual(resolved(input), canonical(destination), input)
        }
    }

    func testFirstNonemptyLineAndInvisibleBoundaryCharacters() throws {
        let destination = try directory("文稿")
        XCTAssertEqual(resolved("\n \n\u{FEFF}\"" + destination.path + "\"\u{200B}\nignored"), canonical(destination))
    }

    func testShellEscapesForWhitespaceAndMetacharacters() throws {
        let destination = try directory("中文 $[1] (note)&x")
        var escaped = destination.path
        for character in [" ", "$", "[", "]", "(", ")", "&"] {
            escaped = escaped.replacingOccurrences(of: character, with: "\\" + character)
        }
        XCTAssertEqual(resolved(escaped), canonical(destination))
    }

    func testConcatenatedSingleQuotesRoundTripTerminalEscapedPath() throws {
        let destination = try directory("O'Brien's notes")
        let escaped = "'" + destination.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        XCTAssertEqual(resolved(escaped), canonical(destination))
        // A quote in a real, unquoted filename must remain a literal quote.
        XCTAssertEqual(resolved(destination.path), canonical(destination))
    }

    func testShellQuoteRulesPreserveBackslashesWithinSingleQuotes() throws {
        let destination = try directory("literal\\$[1]")
        XCTAssertEqual(resolved("'" + destination.path + "'"), canonical(destination))
        let doubleQuoted = "\"" + destination.path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "$", with: "\\$") + "\""
        XCTAssertEqual(resolved(doubleQuoted), canonical(destination))
    }

    func testLiteralBackslashAndQuotesTakePrecedenceOverDecoding() throws {
        let literal = try directory("money\\$dollar")
        _ = try directory("money$dollar")
        XCTAssertEqual(resolved(literal.path), canonical(literal))
        let quote = try directory("literal\"quote")
        XCTAssertEqual(resolved(quote.path), canonical(quote))
        let trailingSpace = try directory("trailing ")
        _ = try directory("trailing")
        XCTAssertEqual(resolved(trailingSpace.path), canonical(trailingSpace))
    }

    func testLiteralMiddleDotDirectoryIsNotATagPrefix() throws {
        let destination = try directory("a · /tmp")
        XCTAssertEqual(resolved(destination.path), canonical(destination))
        XCTAssertEqual(resolved("标签：笔记 · " + destination.path), canonical(destination))
    }

    func testMissingPathCannotBeRescuedByAnExistingSuffix() {
        XCTAssertNil(resolved(root.appendingPathComponent("missing/tmp", isDirectory: true).path + "/"))
        XCTAssertNil(resolved("unrelated prefix " + root.path))
        XCTAssertNil(PathInput.tagName(from: "标签：笔记 · \"/missing/path"))
    }

    func testFileURLUnicodeLocalhostAndPercentEncodingDecodeOnce() throws {
        let destination = try directory("中文 #work 100%")
        XCTAssertEqual(resolved(destination.absoluteString), canonical(destination))
        XCTAssertEqual(resolved("file://" + destination.path), canonical(destination))
        let questionMark = try directory("中文 ?work")
        XCTAssertEqual(resolved("file://" + questionMark.path), canonical(questionMark))
        let rawURLDestination = try directory("中文 work folder")
        XCTAssertEqual(resolved("file://" + rawURLDestination.path), canonical(rawURLDestination))
        let localhost = destination.absoluteString.replacingOccurrences(of: "file:///", with: "file://localhost/")
        XCTAssertEqual(resolved(localhost), canonical(destination))
        let percentLiteral = try directory("percent%20folder")
        _ = try directory("percent folder")
        XCTAssertEqual(resolved(percentLiteral.absoluteString), canonical(percentLiteral))
        XCTAssertEqual(resolved(percentLiteral.path), canonical(percentLiteral))
        // A valid encoded URL must not be decoded repeatedly, even if a twice-decoded target exists.
        let absent = root.appendingPathComponent("absent%20folder")
        _ = try directory("absent folder")
        XCTAssertNil(resolved(absent.absoluteString))
    }

    func testRemoteFileURLCannotSilentlyOpenALocalPath() {
        XCTAssertNil(resolved("file://untrusted.example" + root.path))
    }

    func testFilePathsResolveToFilesRatherThanParentDirectories() throws {
        let file = root.appendingPathComponent("a note.txt")
        try Data("test".utf8).write(to: file)
        XCTAssertEqual(resolved("\"" + file.path + "\""), canonical(file))
    }

    func testTildeAndCompletePasteClassification() {
        XCTAssertEqual(resolved("~"), canonical(FileManager.default.homeDirectoryForCurrentUser))
        for input in ["/tmp", "~", "~/Documents", "\"/tmp/a folder\"", "'/tmp/a folder'", "file:///tmp", "标签：笔记 · '/tmp/a folder'"] {
            XCTAssertTrue(PathInput.isCompletePath(input), input)
        }
        for input in ["part", "relative/path", "text · /tmp"] {
            XCTAssertFalse(PathInput.isCompletePath(input), input)
        }
        XCTAssertEqual(PathInput.tagName(from: "标签：笔记"), "笔记")
        XCTAssertNil(PathInput.tagName(from: "标签：笔记 · /missing/path"))
    }

    func testShellExpressionsAreLiteralAndNeverExpanded() throws {
        let dollarName = try directory("$HOME")
        XCTAssertEqual(resolved(dollarName.path), canonical(dollarName))
        let marker = root.appendingPathComponent("should-not-exist")
        XCTAssertNil(resolved("$(touch " + marker.path + ")"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertNil(resolved("\"/missing/path"))
    }
}

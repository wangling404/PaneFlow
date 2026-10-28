import Foundation

/// Decodes one address-bar path, without running a shell or expanding shell expressions.
public enum PathInput {
    private static let trimSet = CharacterSet.whitespacesAndNewlines.union(
        CharacterSet(charactersIn: "\u{200B}\u{FEFF}\u{200E}\u{200F}"))

    /// Existing literal names take precedence over decorations, escapes, and percent encoding.
    public static func existingURL(from text: String, relativeTo directory: URL) -> URL? {
        let inputs = pathCandidates(text)
        for input in inputs {
            if let url = url(from: input, relativeTo: directory), FileManager.default.fileExists(atPath: url.path) {
                return url.standardizedFileURL
            }
        }
        // A file URL is already decoded exactly once by URL. Only plain paths need this fallback.
        for input in inputs where !input.hasPrefix("file://") {
            if let decoded = input.removingPercentEncoding, decoded != input,
               let url = url(from: decoded, relativeTo: directory), FileManager.default.fileExists(atPath: url.path) {
                return url.standardizedFileURL
            }
        }
        return nil
    }

    /// Complete paths replace the old address even when the field has only an insertion point.
    public static func isCompletePath(_ text: String) -> Bool {
        let input = firstLine(text)
        if hasTagPrefix(input) { return true }
        return pathCandidates(text).contains { looksAbsolute($0) }
    }

    /// Retains the legacy, explicit "标签：名称" navigation syntax.
    public static func tagName(from text: String) -> String? {
        for input in forms(firstLine(text)) where hasTagPrefix(input) {
            guard !input.contains(" · ") else { return nil }
            let name = String(input.dropFirst(3)).trimmingCharacters(in: trimSet)
            return name.isEmpty ? nil : name
        }
        return nil
    }

    private static func firstLine(_ text: String) -> String {
        (text.components(separatedBy: .newlines).first { !$0.trimmingCharacters(in: trimSet).isEmpty } ?? text)
            .trimmingCharacters(in: trimSet)
    }

    private static func pathCandidates(_ text: String) -> [String] {
        var candidates = [String]()
        func append(_ value: String) {
            if !value.isEmpty && !candidates.contains(value) { candidates.append(value) }
        }
        // Preserve genuine names containing quotes, backslashes, whitespace, or newlines.
        append(text)
        let prepared = firstLine(text)
        append(prepared)
        for input in forms(prepared) {
            append(input)
            if let path = legacyPath(input) {
                for value in forms(path) { append(value) }
            }
        }
        return candidates
    }

    private static func forms(_ text: String) -> [String] {
        var result = [text]
        // These are display wrappers, not shell command substitution.
        for (open, close) in [("「", "」"), ("`", "`")] {
            if text.hasPrefix(open), text.hasSuffix(close), text.count >= 2 {
                let unwrapped = String(text.dropFirst().dropLast())
                result.append(unwrapped)
                if let decoded = shellDecoded(unwrapped) { result.append(decoded) }
            }
        }
        if let decoded = shellDecoded(text) { result.append(decoded) }
        return result
    }

    private static func hasTagPrefix(_ text: String) -> Bool {
        text.hasPrefix("标签：") || text.hasPrefix("标签:")
    }

    private static func looksAbsolute(_ text: String) -> Bool {
        text.hasPrefix("/") || text == "~" || text.hasPrefix("~/") || text.hasPrefix("file://")
    }

    private static func legacyPath(_ text: String) -> String? {
        guard hasTagPrefix(text) else { return nil }
        // Only an explicit legacy tag label may contain a display prefix. A real path containing
        // " · /" must never be truncated, including when the resulting suffix happens to exist.
        var searchStart = text.startIndex
        while let separator = text.range(of: " · ", range: searchStart..<text.endIndex) {
            let suffix = String(text[separator.upperBound...]).trimmingCharacters(in: trimSet)
            if forms(suffix).contains(where: looksAbsolute) { return suffix }
            searchStart = separator.upperBound
        }
        return nil
    }

    private static func url(from input: String, relativeTo directory: URL) -> URL? {
        guard !input.isEmpty else { return nil }
        if input.hasPrefix("file://") {
            let authorityAndPath = String(input.dropFirst("file://".count))
            let rawLocalPath: String
            if authorityAndPath.hasPrefix("/") { rawLocalPath = authorityAndPath }
            else if authorityAndPath.lowercased().hasPrefix("localhost/") {
                rawLocalPath = String(authorityAndPath.dropFirst("localhost".count))
            } else { return nil }
            let parsed = URL(string: input)
            let standardURL = parsed.flatMap { $0.isFileURL ? URL(fileURLWithPath: $0.path) : nil }
            if let standardURL, FileManager.default.fileExists(atPath: standardURL.path) { return standardURL }
            // Accept copied, unencoded local file paths containing URL delimiters only after the
            // standard URL target fails. Do not decode again: %2520 must continue to mean %20.
            if input.contains("#") || input.contains("?") {
                let rawURL = URL(fileURLWithPath: rawLocalPath)
                if FileManager.default.fileExists(atPath: rawURL.path) { return rawURL }
            }
            return standardURL
        }
        let path = (input as NSString).expandingTildeInPath
        return path.hasPrefix("/") ? URL(fileURLWithPath: path) : directory.appendingPathComponent(path)
    }

    /// A single shell word: concatenated quotes and backslash escapes are decoded, but variables,
    /// globbing, command substitutions, operators, and additional arguments are never evaluated.
    private static func shellDecoded(_ text: String) -> String? {
        enum Quote { case none, single, double }
        var quote = Quote.none
        let characters = Array(text)
        var result = "", index = 0
        while index < characters.count {
            let char = characters[index]
            switch quote {
            case .single:
                if char == "'" { quote = .none } else { result.append(char) }
            case .double:
                if char == "\"" { quote = .none }
                else if char == "\\" {
                    guard index + 1 < characters.count else { return nil }
                    let next = characters[index + 1]
                    if "$`\"\\\n".contains(next) {
                        if next != "\n" { result.append(next) }
                        index += 1
                    } else { result.append(char) }
                } else { result.append(char) }
            case .none:
                if char == "'" { quote = .single }
                else if char == "\"" { quote = .double }
                else if char == "\\" {
                    guard index + 1 < characters.count else { return nil }
                    index += 1
                    if characters[index] != "\n" { result.append(characters[index]) }
                } else if char.isWhitespace { return nil }
                else { result.append(char) }
            }
            index += 1
        }
        guard quote == .none, !result.isEmpty else { return nil }
        return result
    }
}

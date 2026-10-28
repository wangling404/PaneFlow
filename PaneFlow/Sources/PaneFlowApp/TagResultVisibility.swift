import Foundation

struct TagMutationReport {
    let attempted: Int
    var succeeded = 0
    var failures: [String] = []
}

/// Explicitly opened hidden folders remain browsable; hidden descendants cannot be reintroduced
/// through the known-URL cache or Spotlight. Only inspect ancestors below the shared scope.
enum TagResultVisibility {
    static func includes(_ url: URL, showHidden: Bool, relativeTo base: URL) -> Bool {
        guard !showHidden else { return true }
        // The registry uses canonical URLs. Normalize the scope too so /var and /private/var
        // do not appear to be unrelated trees and accidentally hide every temporary fixture.
        let candidate = url.resolvingSymlinksInPath().standardizedFileURL
        let left = candidate.pathComponents, right = base.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        var shared = 0
        while shared < min(left.count, right.count), left[shared] == right[shared] { shared += 1 }
        let boundary = NSString.path(withComponents: Array(left.prefix(shared)))
        var cursor = candidate
        repeat {
            if cursor.lastPathComponent.hasPrefix(".") || (try? cursor.resourceValues(forKeys: [.isHiddenKey]).isHidden) == true { return false }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == boundary || parent.path == cursor.path { break }
            cursor = parent
        } while cursor.path != "/"
        return true
    }
}

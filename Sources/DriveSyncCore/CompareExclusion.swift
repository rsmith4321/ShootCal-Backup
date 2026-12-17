import Foundation

extension Engine {
    /// Builds a rooted filter for a path returned by Compare. A folder exclusion also
    /// covers a file at the same path if the other side has a different item type.
    public static func exclusionRule(for path: String, folder: Bool) throws -> String {
        let scalars = path.unicodeScalars
        let components = scalars.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, components.allSatisfy({
                  let component = String($0)
                  return !component.isEmpty && component != "." && component != ".."
              }),
              !path.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
              }) else {
            throw fail("ShootCal Backup couldn't save this path as an exclusion. Filter paths must be relative and contain no line breaks or control characters.")
        }
        if folder { return literalFolderExclusionRule(path) }
        var pattern = unicodeSpellingPath(path)
        // Encode trailing whitespace so an edit in Extra Filters preserves the exact name.
        if let last = scalars.last, CharacterSet.whitespaces.contains(last) {
            pattern.unicodeScalars.removeLast()
            pattern += "[\(last)]"
        }
        return "- /" + pattern
    }

    static func unicodeSpellingPath(_ path: String) -> String {
        let components = path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false)
        return components.map { component in
            String(component).map { character in
                let literal = String(character)
                let spellings = [literal, literal.precomposedStringWithCanonicalMapping,
                                 literal.decomposedStringWithCanonicalMapping]
                var seen = Set<Data>()
                let alternatives = spellings.filter { seen.insert(Data($0.utf8)).inserted }.map(escapeGlob)
                if alternatives.count == 1 { return alternatives[0] }
                let escaped = alternatives.map { $0.replacingOccurrences(of: ",", with: "\\,") }
                return "{" + escaped.joined(separator: ",") + "}"
            }.joined()
        }.joined(separator: "/")
    }

    /// Use after validating the source-relative folder path.
    static func literalFolderExclusionRule(_ path: String) -> String {
        // A Mac and Drive can store different Unicode spellings for the same name.
        // rclone matches filters before its sync comparison normalizes file paths.
        "- /" + unicodeSpellingPath(path) + "{,/**}"
    }

    static func literalFolderExclusionRules(_ paths: [String]) -> [String] {
        Set(paths).sorted().map(literalFolderExclusionRule)
    }
}

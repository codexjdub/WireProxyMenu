import Foundation

/// The INI dialect of WireGuard and wireproxy configs: [Section] headers,
/// Key = Value lines, # and ; comments. Section and key names are
/// case-insensitive and stored lowercased; values keep their case.
struct INIFile {
    struct Entry {
        let section: String  // "" for root keys, before the first header
        let block: Int       // which header occurrence (-1 for root keys), so repeated [Peer]s stay apart
        let key: String
        let value: String
    }

    private(set) var entries: [Entry] = []
    /// Every section header in file order, repeats and empty sections included.
    private(set) var sections: [String] = []

    init(_ content: String) {
        var section = ""
        var block = -1
        for rawLine in content.components(separatedBy: .newlines) {
            let line = Self.stripComment(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces).lowercased()
                block += 1
                sections.append(section)
            } else if let eq = line.firstIndex(of: "=") {
                entries.append(Entry(section: section, block: block,
                                     key: String(line[..<eq]).trimmingCharacters(in: .whitespaces).lowercased(),
                                     value: String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)))
            }
        }
    }

    init?(contentsOf url: URL) {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        self.init(content)
    }

    func hasSection(_ name: String) -> Bool {
        sections.contains(name)
    }

    /// The keys set in a section, across all of its blocks.
    func keys(in section: String) -> Set<String> {
        Set(entries.lazy.filter { $0.section == section }.map(\.key))
    }

    func values(of key: String, in section: String) -> [String] {
        entries.filter { $0.section == section && $0.key == key }.map(\.value)
    }

    /// The line up to its comment, if it has one.
    static func stripComment(_ line: String) -> String {
        guard let mark = line.firstIndex(where: { $0 == "#" || $0 == ";" }) else { return line }
        return String(line[..<mark])
    }
}

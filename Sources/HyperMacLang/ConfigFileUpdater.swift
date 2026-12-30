import Foundation

/// Non-destructively updates or inserts `key = value` inside a named section block of `hypermac.conf`
/// so interactive Omarchy Menu toggles (square corners, bar style, borders, dimming, layout, theme) persist across reloads.
public enum ConfigFileUpdater {
    @discardableResult
    public static func updateSectionKey(
        section: String,
        key: String,
        value: String,
        in fileURL: URL = HyprlangParser.defaultConfigURL()
    ) -> Bool {
        guard let original = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return false
        }

        let targetSection = section.lowercased()
        let targetKey = key.lowercased()
        var lines = original.components(separatedBy: "\n")
        var currentSection: String? = nil
        var closingBraceLineOfSection: Int? = nil
        var updatedInPlace = false

        for idx in lines.indices {
            let clean = HyprlangParser.stripComments(lines[idx]).trimmingCharacters(in: .whitespaces)
            if clean.isEmpty { continue }

            if clean.hasSuffix("{") && !clean.contains("=") {
                let secName = clean.dropLast().trimmingCharacters(in: .whitespaces).lowercased()
                currentSection = secName
                continue
            }

            if clean == "}" {
                if currentSection == targetSection {
                    closingBraceLineOfSection = idx
                }
                currentSection = nil
                continue
            }

            if currentSection == targetSection, let eq = clean.firstIndex(of: "=") {
                let existingKey = clean[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                if existingKey == targetKey {
                    let leadingIndent = lines[idx].prefix(while: { $0 == " " || $0 == "\t" })
                    let indent = leadingIndent.isEmpty ? "    " : String(leadingIndent)
                    lines[idx] = "\(indent)\(key) = \(value)"
                    updatedInPlace = true
                    break
                }
            }
        }

        if !updatedInPlace {
            if let braceIdx = closingBraceLineOfSection {
                lines.insert("    \(key) = \(value)", at: braceIdx)
            } else {
                lines.append("")
                lines.append("\(section) {")
                lines.append("    \(key) = \(value)")
                lines.append("}")
            }
        }

        let updatedText = lines.joined(separator: "\n")
        do {
            try updatedText.write(to: fileURL, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }
}

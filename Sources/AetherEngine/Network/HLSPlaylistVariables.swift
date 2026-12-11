import Foundation

/// Resolve variables against the origin before a relay replaces its URLs. Imported
/// values belong to the particular multivariant playlist that named this child.
struct HLSPlaylistVariables {
    let body: String
    let definitions: [String: String]

    init(_ playlist: String, origin: URL, imports: [String: String] = [:]) throws {
        guard playlist.contains("#EXT-X-DEFINE:") || playlist.contains("{$") else {
            body = playlist
            definitions = [:]
            return
        }
        let query = URLComponents(url: origin, resolvingAgainstBaseURL: true)?.queryItems ?? []
        var values: [String: String] = [:]
        var result = ""
        let maxBytes = 4 << 20
        var count = 0
        func expand(_ text: String) throws -> String {
            var remaining = text[...]
            var expanded = ""
            func append(_ part: Substring) throws {
                count += part.utf8.count
                guard count <= maxBytes else { throw Failure.invalidPlaylist }
                expanded.append(contentsOf: part)
            }
            while let start = remaining.range(of: "{$") {
                try append(remaining[..<start.lowerBound])
                guard let end = remaining[start.upperBound...].firstIndex(of: "}"),
                      let value = values[String(remaining[start.upperBound..<end])] else {
                    throw Failure.invalidPlaylist
                }
                try append(value[...])
                remaining = remaining[remaining.index(after: end)...]
            }
            try append(remaining)
            return expanded
        }
        for rawLine in playlist.components(separatedBy: "\n") {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            if line.hasPrefix("#EXT-X-DEFINE:") {
                let name: String
                let value: String
                if let key = HLSPlaylistParser.attribute("NAME", in: line),
                   let literal = HLSPlaylistParser.attribute("VALUE", in: line) {
                    (name, value) = (key, try expand(literal))
                } else if let key = HLSPlaylistParser.attribute("IMPORT", in: line), let imported = imports[key] {
                    (name, value) = (key, imported)
                } else if let key = HLSPlaylistParser.attribute("QUERYPARAM", in: line),
                          let component = query.first(where: { $0.name == key })?.value,
                          !component.contains(where: { $0 == "\"" || $0.isNewline }) {
                    (name, value) = (key, component)
                } else { throw Failure.invalidPlaylist }
                guard !name.isEmpty, name.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                    || (48...57).contains($0) || $0 == 45 || $0 == 95 }), values[name] == nil else {
                    throw Failure.invalidPlaylist
                }
                values[name] = value
                continue
            }
            if !line.hasPrefix("#") || line.hasPrefix("#EXT-X-") {
                result += try expand(line)
            } else {
                count += line.utf8.count
                result += line
            }
            count += 1
            guard count <= maxBytes else { throw Failure.invalidPlaylist }
            result += "\n"
        }
        if !values.isEmpty, result.contains("#EXT-X-STREAM-INF:") || result.contains("#EXT-X-I-FRAME-STREAM-INF:") {
            // Each child carries its own sealed import scope. Bound the total
            // expansion even for a master with many children and large values.
            let scopeBytes = try JSONEncoder().encode(values).count
            let children = result.split(separator: "\n").filter {
                !$0.hasPrefix("#") || $0.hasPrefix("#EXT-X-MEDIA:") || $0.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:")
                    || $0.hasPrefix("#EXT-X-IMAGE-STREAM-INF:")
            }.count
            guard scopeBytes <= maxBytes / 2 / max(1, children) else { throw Failure.invalidPlaylist }
        }
        body = result
        definitions = values
    }

    enum Failure: Error { case invalidPlaylist }
}

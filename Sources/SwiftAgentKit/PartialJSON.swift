import Foundation

/// Incremental scanner that extracts complete top-level JSON members from streamed text.
///
/// The scanner tracks byte offsets across UTF-8 splits, quoted strings, escapes and nesting.
/// Each completed top-level member value is parsed with the same strict ``JSONValue`` parser
/// used for final output, and the scanner emits a replaceable partial snapshot.
struct PartialJSONScanner: Sendable {
    private var bytes: [UInt8] = []
    private var root: Root?
    private var processedMembers = 0
    private var snapshot: JSONValue?
    private var rootStringValue: JSONValue?
    private var dead = false

    private enum Root {
        case object
        case array
        case string
    }

    /// Creates an empty scanner.
    init() {}

    /// Appends a streamed text fragment and returns a new partial snapshot when one changed.
    mutating func append(_ delta: String) -> JSONValue? {
        guard !dead else { return nil }
        bytes.append(contentsOf: delta.utf8)
        return update()
    }

    /// Replaces the accumulated buffer with a complete current rendering and returns the latest snapshot.
    mutating func reset(to text: String) -> JSONValue? {
        bytes = Array(text.utf8)
        root = nil
        processedMembers = 0
        snapshot = nil
        rootStringValue = nil
        dead = false
        return update()
    }

    /// The latest emitted snapshot, if any.
    var currentSnapshot: JSONValue? {
        snapshot
    }

    private mutating func update() -> JSONValue? {
        if dead { return nil }
        if root == nil {
            guard let first = bytes.firstIndex(where: { !Self.isWhitespace($0) }) else { return nil }
            switch bytes[first] {
            case 0x7B:
                root = .object
            case 0x5B:
                root = .array
            case 0x22:
                root = .string
            default:
                dead = true
                return nil
            }
        }
        switch root {
        case .none:
            return nil
        case .string:
            guard rootStringValue == nil else { return nil }
            guard let value = Self.parseRootString(bytes) else { return nil }
            rootStringValue = value
            snapshot = value
            return value
        case .object:
            let members = Self.scanMembers(bytes, object: true)
            guard members.count > processedMembers else { return nil }
            var object = snapshot?.objectValue ?? [:]
            var changed = false
            for member in members[processedMembers...] {
                defer { processedMembers += 1 }
                guard let key = member.key,
                      let parsed = try? JSONValue(parsing: Data(member.value)) else {
                    continue
                }
                object[key] = parsed
                changed = true
            }
            if changed {
                snapshot = .object(object)
                return snapshot
            }
            return nil
        case .array:
            let members = Self.scanMembers(bytes, object: false)
            guard members.count > processedMembers else { return nil }
            var array = snapshot?.arrayValue ?? []
            var changed = false
            for member in members[processedMembers...] {
                defer { processedMembers += 1 }
                guard let parsed = try? JSONValue(parsing: Data(member.value)) else {
                    continue
                }
                array.append(parsed)
                changed = true
            }
            if changed {
                snapshot = .array(array)
                return snapshot
            }
            return nil
        }
    }

    private struct Member {
        let key: String?
        let value: [UInt8]
    }

    private static func scanMembers(_ bytes: [UInt8], object: Bool) -> [Member] {
        guard let open = bytes.firstIndex(where: { !isWhitespace($0) }) else { return [] }
        let expectedOpen: UInt8 = object ? 0x7B : 0x5B
        let expectedClose: UInt8 = object ? 0x7D : 0x5D
        guard bytes[open] == expectedOpen else { return [] }
        var index = open + 1
        var members: [Member] = []
        while true {
            skipWhitespace(bytes, &index)
            guard index < bytes.count else { return members }
            if bytes[index] == expectedClose {
                return members
            }
            if object {
                guard bytes[index] == 0x22, let stringEnd = scanStringEnd(bytes, start: index) else {
                    return members
                }
                guard let keyValue = try? JSONValue(parsing: Data(bytes[index..<stringEnd])),
                      case .string(let key) = keyValue else {
                    return members
                }
                index = stringEnd
                skipWhitespace(bytes, &index)
                guard index < bytes.count, bytes[index] == 0x3A else {
                    return members
                }
                index += 1
                skipWhitespace(bytes, &index)
                guard let valueEnd = scanValueEnd(bytes, start: index) else {
                    return members
                }
                members.append(Member(key: key, value: Array(bytes[index..<valueEnd])))
                index = valueEnd
            } else {
                guard let valueEnd = scanValueEnd(bytes, start: index) else {
                    return members
                }
                members.append(Member(key: nil, value: Array(bytes[index..<valueEnd])))
                index = valueEnd
            }
            skipWhitespace(bytes, &index)
            guard index < bytes.count else { return members }
            if bytes[index] == 0x2C {
                index += 1
                continue
            }
            if bytes[index] == expectedClose {
                return members
            }
            return members
        }
    }

    private static func scanStringEnd(_ bytes: [UInt8], start: Int) -> Int? {
        guard start < bytes.count, bytes[start] == 0x22 else { return nil }
        var index = start + 1
        var escaped = false
        while index < bytes.count {
            let byte = bytes[index]
            if escaped {
                escaped = false
                index += 1
                continue
            }
            if byte == 0x5C {
                escaped = true
                index += 1
                continue
            }
            if byte == 0x22 {
                return index + 1
            }
            index += 1
        }
        return nil
    }

    private static func scanValueEnd(_ bytes: [UInt8], start: Int) -> Int? {
        guard start < bytes.count else { return nil }
        let first = bytes[start]
        switch first {
        case 0x22:
            return scanStringEnd(bytes, start: start)
        case 0x7B, 0x5B:
            var depth = 0
            var index = start
            var inString = false
            var escaped = false
            while index < bytes.count {
                let byte = bytes[index]
                if inString {
                    if escaped {
                        escaped = false
                    } else if byte == 0x5C {
                        escaped = true
                    } else if byte == 0x22 {
                        inString = false
                    }
                } else {
                    switch byte {
                    case 0x22:
                        inString = true
                    case 0x7B, 0x5B:
                        depth += 1
                    case 0x7D, 0x5D:
                        depth -= 1
                        if depth == 0 {
                            return index + 1
                        }
                    default:
                        break
                    }
                }
                index += 1
            }
            return nil
        case 0x2C, 0x7D, 0x5D, 0x3A:
            return nil
        default:
            var index = start
            while index < bytes.count {
                let byte = bytes[index]
                if isWhitespace(byte) || byte == 0x2C || byte == 0x7D || byte == 0x5D {
                    return index > start ? index : nil
                }
                index += 1
            }
            return nil
        }
    }

    private static func parseRootString(_ bytes: [UInt8]) -> JSONValue? {
        guard let start = bytes.firstIndex(where: { !isWhitespace($0) }),
              let end = scanStringEnd(bytes, start: start),
              let value = try? JSONValue(parsing: Data(bytes[start..<end])) else {
            return nil
        }
        return value
    }

    private static func skipWhitespace(_ bytes: [UInt8], _ index: inout Int) {
        while index < bytes.count, isWhitespace(bytes[index]) {
            index += 1
        }
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
}
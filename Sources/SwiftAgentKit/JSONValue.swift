import Foundation

/// Bounds applied while parsing JSON text.
public struct JSONParsingLimits: Sendable, Hashable, Codable {
    /// Maximum accepted document size in UTF-8 bytes.
    public var maxBytes: Int
    /// Maximum accepted container nesting depth.
    public var maxDepth: Int

    /// Creates parsing limits. Defaults accept documents up to 1 MiB and 64 levels deep.
    public init(maxBytes: Int = 1_048_576, maxDepth: Int = 64) {
        self.maxBytes = maxBytes
        self.maxDepth = maxDepth
    }

    /// Default parsing limits: 1 MiB and 64 levels of nesting.
    public static let `default` = JSONParsingLimits()
}

/// A JSON value used for tool arguments, structured output and opaque provider payloads.
///
/// Supported numbers are finite and have magnitude at most `9_007_199_254_740_991`
/// (the largest integer exactly representable by an IEEE-754 double). Larger or
/// non-finite numbers are rejected during parsing and encoding.
public enum JSONValue: Sendable, Hashable {
    /// JSON `null`.
    case null
    /// JSON boolean.
    case bool(Bool)
    /// JSON number. Always finite and within the supported exact range.
    case number(Double)
    /// JSON string.
    case string(String)
    /// JSON array.
    case array([JSONValue])
    /// JSON object. Object keys are unique when produced by the SDK parser.
    case object([String: JSONValue])

    /// Largest numeric magnitude supported by the strict parser and encoder.
    public static let maxSupportedNumberMagnitude: Double = 9_007_199_254_740_991

    /// Parses JSON text while enforcing size, depth, UTF-8, duplicate-key and numeric-range rules.
    ///
    /// - Throws: An ``AIError`` with kind ``AIError/Kind/invalidJSON`` when the text is malformed
    ///   or violates a limit.
    public init(parsing string: String, limits: JSONParsingLimits = .default) throws {
        try self.init(parsing: Data(string.utf8), limits: limits)
    }

    /// Parses UTF-8 JSON bytes while enforcing size, depth, duplicate-key and numeric-range rules.
    ///
    /// - Throws: An ``AIError`` with kind ``AIError/Kind/invalidJSON`` when the bytes are malformed
    ///   or violate a limit.
    public init(parsing data: Data, limits: JSONParsingLimits = .default) throws {
        guard limits.maxBytes >= 0, limits.maxDepth >= 1 else {
            throw AIError(kind: .configuration, message: "JSON parsing limits must be non-negative and allow at least one level of nesting.")
        }
        guard data.count <= limits.maxBytes else {
            throw AIError(kind: .invalidJSON, message: "JSON document exceeds the maximum size of \(limits.maxBytes) bytes.")
        }
        var parser = StrictJSONParser(bytes: Array(data), limits: limits)
        self = try parser.parseDocument()
    }

    /// Encodes the value as compact JSON text.
    ///
    /// - Parameter sortedKeys: Whether object keys are sorted deterministically.
    /// - Throws: An ``AIError`` with kind ``AIError/Kind/invalidJSON`` if the value contains a
    ///   non-finite or out-of-range number.
    public func encodedString(sortedKeys: Bool = false) throws -> String {
        var output = ""
        try writeJSON(self, sortedKeys: sortedKeys, into: &output)
        return output
    }

    /// Encodes the value as compact UTF-8 JSON data.
    ///
    /// - Parameter sortedKeys: Whether object keys are sorted deterministically.
    /// - Throws: An ``AIError`` with kind ``AIError/Kind/invalidJSON`` if the value contains a
    ///   non-finite or out-of-range number.
    public func encodedData(sortedKeys: Bool = false) throws -> Data {
        Data(try encodedString(sortedKeys: sortedKeys).utf8)
    }

    /// The string payload when the value is a JSON string, otherwise `nil`.
    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// The boolean payload when the value is a JSON boolean, otherwise `nil`.
    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    /// The numeric payload when the value is a JSON number, otherwise `nil`.
    public var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    /// The exact integer value when the value is an integral JSON number fitting in `Int`.
    public var integerValue: Int? {
        guard case .number(let value) = self, value.isFinite, value.rounded(.towardZero) == value else {
            return nil
        }
        guard value >= Double(Int.min), value <= Double(Int.max) else {
            return nil
        }
        return Int(value)
    }

    /// The array elements when the value is a JSON array, otherwise `nil`.
    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    /// The object members when the value is a JSON object, otherwise `nil`.
    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// Accesses an object member by key, returning `nil` for non-objects or absent keys.
    public subscript(key: String) -> JSONValue? {
        guard case .object(let object) = self else { return nil }
        return object[key]
    }

    /// A short name of the JSON type, used in validation issues.
    public var typeName: String {
        switch self {
        case .null: return "null"
        case .bool: return "boolean"
        case .number: return "number"
        case .string: return "string"
        case .array: return "array"
        case .object: return "object"
        }
    }
}

extension JSONValue: Codable {
    /// Decodes a value from a standard single-value container.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
            return
        }
        if let value = try? container.decode(Int.self) {
            self = .number(Double(value))
            return
        }
        if let value = try? container.decode(Double.self) {
            guard value.isFinite else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "JSON numbers must be finite.")
            }
            self = .number(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
            return
        }
        if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
            return
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value.")
    }

    /// Encodes the value into a standard single-value container.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .number(let value):
            guard value.isFinite else {
                throw EncodingError.invalidValue(value, EncodingError.Context(codingPath: encoder.codingPath, debugDescription: "JSON numbers must be finite."))
            }
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

private func writeJSON(_ value: JSONValue, sortedKeys: Bool, into output: inout String) throws {
    switch value {
    case .null:
        output += "null"
    case .bool(let flag):
        output += flag ? "true" : "false"
    case .number(let number):
        guard number.isFinite, abs(number) <= JSONValue.maxSupportedNumberMagnitude else {
            throw AIError(kind: .invalidJSON, message: "JSON number is non-finite or outside the supported range.")
        }
        if number == 0 {
            output += "0"
        } else if number.rounded(.towardZero) == number {
            output += String(Int64(number))
        } else {
            output += String(number)
        }
    case .string(let string):
        writeJSONString(string, into: &output)
    case .array(let elements):
        output += "["
        for (index, element) in elements.enumerated() {
            if index > 0 { output += "," }
            try writeJSON(element, sortedKeys: sortedKeys, into: &output)
        }
        output += "]"
    case .object(let members):
        output += "{"
        let keys = sortedKeys ? members.keys.sorted() : Array(members.keys)
        for (index, key) in keys.enumerated() {
            if index > 0 { output += "," }
            writeJSONString(key, into: &output)
            output += ":"
            if let member = members[key] {
                try writeJSON(member, sortedKeys: sortedKeys, into: &output)
            }
        }
        output += "}"
    }
}

private func writeJSONString(_ string: String, into output: inout String) {
    output += "\""
    for scalar in string.unicodeScalars {
        switch scalar {
        case "\"": output += "\\\""
        case "\\": output += "\\\\"
        case "\u{08}": output += "\\b"
        case "\u{0C}": output += "\\f"
        case "\n": output += "\\n"
        case "\r": output += "\\r"
        case "\t": output += "\\t"
        default:
            if scalar.value < 0x20 {
                let hex = String(scalar.value, radix: 16, uppercase: false)
                output += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
    }
    output += "\""
}

private struct StrictJSONParser {
    let bytes: [UInt8]
    let limits: JSONParsingLimits
    var index = 0

    mutating func parseDocument() throws -> JSONValue {
        skipWhitespace()
        guard index < bytes.count else {
            throw failure("empty document")
        }
        let value = try parseValue(depth: 0)
        skipWhitespace()
        guard index == bytes.count else {
            throw failure("unexpected trailing content")
        }
        return value
    }

    private mutating func parseValue(depth: Int) throws -> JSONValue {
        skipWhitespace()
        guard index < bytes.count else {
            throw failure("unexpected end of input")
        }
        switch bytes[index] {
        case 0x7B:
            guard depth + 1 <= limits.maxDepth else { throw failure("nesting exceeds maximum depth") }
            return try parseObject(depth: depth + 1)
        case 0x5B:
            guard depth + 1 <= limits.maxDepth else { throw failure("nesting exceeds maximum depth") }
            return try parseArray(depth: depth + 1)
        case 0x22:
            return .string(try parseString())
        case 0x74:
            try expectLiteral("true")
            return .bool(true)
        case 0x66:
            try expectLiteral("false")
            return .bool(false)
        case 0x6E:
            try expectLiteral("null")
            return .null
        case 0x2D, 0x30...0x39:
            return .number(try parseNumber())
        default:
            throw failure("unexpected character")
        }
    }

    private mutating func parseObject(depth: Int) throws -> JSONValue {
        index += 1
        skipWhitespace()
        var object: [String: JSONValue] = [:]
        if index < bytes.count, bytes[index] == 0x7D {
            index += 1
            return .object(object)
        }
        while true {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == 0x22 else {
                throw failure("expected object key")
            }
            let keyOffset = index
            let key = try parseString()
            if object[key] != nil {
                index = keyOffset
                throw failure("duplicate object key")
            }
            skipWhitespace()
            guard index < bytes.count, bytes[index] == 0x3A else {
                throw failure("expected colon after object key")
            }
            index += 1
            let value = try parseValue(depth: depth)
            object[key] = value
            skipWhitespace()
            guard index < bytes.count else {
                throw failure("unterminated object")
            }
            if bytes[index] == 0x2C {
                index += 1
                continue
            }
            if bytes[index] == 0x7D {
                index += 1
                return .object(object)
            }
            throw failure("expected comma or closing brace")
        }
    }

    private mutating func parseArray(depth: Int) throws -> JSONValue {
        index += 1
        skipWhitespace()
        var array: [JSONValue] = []
        if index < bytes.count, bytes[index] == 0x5D {
            index += 1
            return .array(array)
        }
        while true {
            let value = try parseValue(depth: depth)
            array.append(value)
            skipWhitespace()
            guard index < bytes.count else {
                throw failure("unterminated array")
            }
            if bytes[index] == 0x2C {
                index += 1
                continue
            }
            if bytes[index] == 0x5D {
                index += 1
                return .array(array)
            }
            throw failure("expected comma or closing bracket")
        }
    }

    private mutating func parseString() throws -> String {
        guard index < bytes.count, bytes[index] == 0x22 else {
            throw failure("expected string")
        }
        index += 1
        var result = ""
        var rawBytes: [UInt8] = []
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x22 {
                try flushStringBytes(&rawBytes, into: &result)
                index += 1
                return result
            }
            if byte == 0x5C {
                try flushStringBytes(&rawBytes, into: &result)
                index += 1
                guard index < bytes.count else {
                    throw failure("unterminated escape sequence")
                }
                let escape = bytes[index]
                index += 1
                switch escape {
                case 0x22: result.append("\"")
                case 0x5C: result.append("\\")
                case 0x2F: result.append("/")
                case 0x62: result.append("\u{08}")
                case 0x66: result.append("\u{0C}")
                case 0x6E: result.append("\n")
                case 0x72: result.append("\r")
                case 0x74: result.append("\t")
                case 0x75:
                    let unit = try parseHexCodeUnit()
                    if unit >= 0xD800 && unit <= 0xDBFF {
                        guard index + 1 < bytes.count, bytes[index] == 0x5C, bytes[index + 1] == 0x75 else {
                            throw failure("unpaired high surrogate")
                        }
                        index += 2
                        let low = try parseHexCodeUnit()
                        guard low >= 0xDC00 && low <= 0xDFFF else {
                            throw failure("invalid low surrogate")
                        }
                        let scalarValue = 0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(low) - 0xDC00)
                        guard let scalar = UnicodeScalar(scalarValue) else {
                            throw failure("invalid Unicode scalar")
                        }
                        result.unicodeScalars.append(scalar)
                    } else if unit >= 0xDC00 && unit <= 0xDFFF {
                        throw failure("unpaired low surrogate")
                    } else {
                        guard let scalar = UnicodeScalar(UInt32(unit)) else {
                            throw failure("invalid Unicode escape")
                        }
                        result.unicodeScalars.append(scalar)
                    }
                default:
                    throw failure("invalid escape sequence")
                }
            } else if byte < 0x20 {
                throw failure("unescaped control character in string")
            } else {
                rawBytes.append(byte)
                index += 1
            }
        }
        throw failure("unterminated string")
    }

    private mutating func flushStringBytes(_ rawBytes: inout [UInt8], into result: inout String) throws {
        guard !rawBytes.isEmpty else { return }
        guard let decoded = String(bytes: rawBytes, encoding: .utf8) else {
            throw failure("invalid UTF-8 in string")
        }
        result += decoded
        rawBytes.removeAll(keepingCapacity: true)
    }

    private mutating func parseHexCodeUnit() throws -> UInt16 {
        guard index + 4 <= bytes.count else {
            throw failure("incomplete Unicode escape")
        }
        var value: UInt16 = 0
        for _ in 0..<4 {
            let byte = bytes[index]
            index += 1
            let digit: UInt16
            switch byte {
            case 0x30...0x39: digit = UInt16(byte - 0x30)
            case 0x41...0x46: digit = UInt16(byte - 0x41) + 10
            case 0x61...0x66: digit = UInt16(byte - 0x61) + 10
            default:
                throw failure("invalid Unicode escape")
            }
            value = value << 4 | digit
        }
        return value
    }

    private mutating func parseNumber() throws -> Double {
        let start = index
        if index < bytes.count, bytes[index] == 0x2D {
            index += 1
        }
        guard index < bytes.count else {
            throw failure("invalid number")
        }
        if bytes[index] == 0x30 {
            index += 1
            if index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                throw failure("leading zeros are not allowed in numbers")
            }
        } else if bytes[index] >= 0x31, bytes[index] <= 0x39 {
            index += 1
            while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                index += 1
            }
        } else {
            throw failure("invalid number")
        }
        if index < bytes.count, bytes[index] == 0x2E {
            index += 1
            let fractionStart = index
            while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                index += 1
            }
            guard index > fractionStart else {
                throw failure("invalid number fraction")
            }
        }
        if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {
            index += 1
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D {
                index += 1
            }
            let exponentStart = index
            while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                index += 1
            }
            guard index > exponentStart else {
                throw failure("invalid number exponent")
            }
        }
        guard let token = String(bytes: bytes[start..<index], encoding: .utf8), let value = Double(token) else {
            throw failure("invalid number")
        }
        guard value.isFinite, abs(value) <= JSONValue.maxSupportedNumberMagnitude else {
            throw failure("number is outside the supported range")
        }
        return value
    }

    private mutating func expectLiteral(_ literal: String) throws {
        let literalBytes = Array(literal.utf8)
        guard index + literalBytes.count <= bytes.count else {
            throw failure("invalid literal")
        }
        for offset in 0..<literalBytes.count where bytes[index + offset] != literalBytes[offset] {
            throw failure("invalid literal")
        }
        index += literalBytes.count
    }

    private mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D:
                index += 1
            default:
                return
            }
        }
    }

    private func failure(_ reason: String) -> AIError {
        AIError(kind: .invalidJSON, message: "Invalid JSON at byte \(index): \(reason).")
    }
}
import SwiftDiagnostics
import SwiftSyntax

/// An error diagnosed at a syntax node during `@Schema` expansion.
struct SchemaMacroError: Error {
    let node: Syntax
    let message: String

    init(_ node: some SyntaxProtocol, _ message: String) {
        self.node = Syntax(node)
        self.message = message
    }
}

/// The diagnostic message used for all `@Schema` expansion errors.
struct SchemaMacroDiagnostic: DiagnosticMessage, Sendable {
    let message: String
    let diagnosticID = MessageID(domain: "SwiftAgentKitMacros", id: "Schema")
    let severity: DiagnosticSeverity = .error
}

/// Escapes a string as a Swift string literal.
func swiftStringLiteral(_ value: String) -> String {
    var result = "\""
    for scalar in value.unicodeScalars {
        switch scalar {
        case "\\":
            result += "\\\\"
        case "\"":
            result += "\\\""
        case "\n":
            result += "\\n"
        case "\r":
            result += "\\r"
        case "\t":
            result += "\\t"
        case "\0":
            result += "\\0"
        default:
            if scalar.value < 0x20 || scalar.value == 0x7F {
                result += "\\u{\(String(scalar.value, radix: 16))}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
    }
    result += "\""
    return result
}

/// Decodes a plain single-line Swift string literal into its runtime value.
func decodedStringLiteral(_ expression: ExprSyntax, purpose: String) throws -> String {
    guard let literal = expression.as(StringLiteralExprSyntax.self) else {
        throw SchemaMacroError(
            expression,
            "\(purpose) must be a literal string, not '\(expression.trimmedDescription)'."
        )
    }
    guard literal.openingPounds == nil, literal.openingQuote.text == "\"", literal.closingQuote.text == "\"" else {
        throw SchemaMacroError(expression, "\(purpose) must be a plain single-line string literal.")
    }
    var result = ""
    for segment in literal.segments {
        switch segment {
        case .stringSegment(let text):
            result += try decodeEscapes(in: text.content.text, node: expression, purpose: purpose)
        case .expressionSegment:
            throw SchemaMacroError(expression, "\(purpose) must not contain string interpolation.")
        }
    }
    return result
}

private func decodeEscapes(in raw: String, node: ExprSyntax, purpose: String) throws -> String {
    var result = ""
    var iterator = raw.unicodeScalars.makeIterator()
    while let scalar = iterator.next() {
        guard scalar == "\\" else {
            result.unicodeScalars.append(scalar)
            continue
        }
        guard let escape = iterator.next() else {
            throw SchemaMacroError(node, "\(purpose) contains an incomplete escape sequence.")
        }
        switch escape {
        case "0":
            result.append("\0")
        case "\\":
            result.append("\\")
        case "t":
            result.append("\t")
        case "n":
            result.append("\n")
        case "r":
            result.append("\r")
        case "\"":
            result.append("\"")
        case "'":
            result.append("'")
        case "u":
            guard iterator.next() == "{" else {
                throw SchemaMacroError(node, "\(purpose) contains an invalid Unicode escape sequence.")
            }
            var hex = ""
            var closed = false
            while let character = iterator.next() {
                if character == "}" {
                    closed = true
                    break
                }
                hex.unicodeScalars.append(character)
            }
            guard closed, let value = UInt32(hex, radix: 16), let decoded = Unicode.Scalar(value) else {
                throw SchemaMacroError(node, "\(purpose) contains an invalid Unicode escape sequence.")
            }
            result.unicodeScalars.append(decoded)
        default:
            throw SchemaMacroError(node, "\(purpose) contains an unsupported escape sequence '\\\(escape)'.")
        }
    }
    return result
}
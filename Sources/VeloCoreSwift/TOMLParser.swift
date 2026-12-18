import Foundation

public enum TOMLValue: Sendable, Equatable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case array([TOMLValue])
    case table([String: TOMLValue])

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int64? {
        if case .int(let i) = self { return i }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [TOMLValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var tableValue: [String: TOMLValue]? {
        if case .table(let t) = self { return t }
        return nil
    }

    public var stringArrayValue: [String]? {
        guard case .array(let arr) = self else { return nil }
        return arr.compactMap(\.stringValue)
    }
}

public struct TOMLParseError: Error, Sendable, LocalizedError, Equatable {
    public let line: Int
    public let message: String

    public init(line: Int, message: String) {
        self.line = line
        self.message = message
    }

    public var errorDescription: String? {
        "TOML parse error at line \(line): \(message)"
    }
}

public enum TOMLParser {
    public static func parse(_ input: String) throws -> [String: TOMLValue] {
        var scanner = Scanner(input: input)
        return try scanner.parseDocument()
    }

    public static func serialize(_ root: [String: TOMLValue]) -> String {
        var lines: [String] = []
        serializeTable(root, prefix: [], into: &lines, emitHeader: false)
        return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    }

    // MARK: - Serializer

    private static func serializeTable(
        _ table: [String: TOMLValue],
        prefix: [String],
        into lines: inout [String],
        emitHeader: Bool
    ) {
        if emitHeader && !prefix.isEmpty {
            if !lines.isEmpty && lines.last != "" {
                lines.append("")
            }
            lines.append("[\(prefix.map(formatKeySegment).joined(separator: "."))]")
        }

        let sortedKeys = table.keys.sorted()

        // 1. Scalar and simple array keys first
        for key in sortedKeys {
            guard let val = table[key] else { continue }
            switch val {
            case .table:
                continue
            case .array(let items) where !items.isEmpty && items.allSatisfy({ if case .table = $0 { return true }; return false }):
                continue
            default:
                lines.append("\(formatKeySegment(key)) = \(formatValue(val))")
            }
        }

        // 2. Sub-tables
        for key in sortedKeys {
            guard case .table(let sub) = table[key] else { continue }
            serializeTable(sub, prefix: prefix + [key], into: &lines, emitHeader: true)
        }

        // 3. Array of tables [[...]]
        for key in sortedKeys {
            guard case .array(let items) = table[key],
                  !items.isEmpty,
                  items.allSatisfy({ if case .table = $0 { return true }; return false }) else {
                continue
            }
            let path = (prefix + [key]).map(formatKeySegment).joined(separator: ".")
            for item in items {
                guard case .table(let sub) = item else { continue }
                if !lines.isEmpty && lines.last != "" {
                    lines.append("")
                }
                lines.append("[[\(path)]]")
                serializeTable(sub, prefix: prefix + [key], into: &lines, emitHeader: false)
            }
        }
    }

    private static func formatKeySegment(_ key: String) -> String {
        let bareAllowed = !key.isEmpty && key.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z") ||
            (scalar >= "a" && scalar <= "z") ||
            (scalar >= "0" && scalar <= "9") ||
            scalar == "_" || scalar == "-"
        }
        return bareAllowed ? key : formatString(key)
    }

    private static func formatValue(_ val: TOMLValue) -> String {
        switch val {
        case .string(let s):
            return formatString(s)
        case .int(let i):
            return "\(i)"
        case .double(let d):
            if d.isNaN { return "nan" }
            if d.isInfinite { return d.sign == .minus ? "-inf" : "inf" }
            let s = String(d)
            return s.contains(".") || s.contains("e") || s.contains("E") ? s : "\(s).0"
        case .bool(let b):
            return b ? "true" : "false"
        case .array(let arr):
            return "[" + arr.map(formatValue).joined(separator: ", ") + "]"
        case .table(let tbl):
            let inner = tbl.keys.sorted().compactMap { k -> String? in
                guard let v = tbl[k] else { return nil }
                return "\(formatKeySegment(k)) = \(formatValue(v))"
            }.joined(separator: ", ")
            return "{ \(inner) }"
        }
    }

    private static func formatString(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    // MARK: - Scanner / Parser

    private struct Scanner {
        private let chars: [Character]
        private var index: Int = 0
        private var line: Int = 1

        init(input: String) {
            self.chars = Array(input)
        }

        private var isAtEnd: Bool { index >= chars.count }

        private func peek(_ offset: Int = 0) -> Character? {
            let idx = index + offset
            guard idx >= 0 && idx < chars.count else { return nil }
            return chars[idx]
        }

        @discardableResult
        private mutating func advance() -> Character? {
            guard index < chars.count else { return nil }
            let c = chars[index]
            index += 1
            if c == "\n" { line += 1 }
            return c
        }

        private mutating func skipHorizontalWhitespace() {
            while let c = peek(), c == " " || c == "\t" {
                advance()
            }
        }

        private mutating func skipWhitespaceAndComments(newlines: Bool) {
            while let c = peek() {
                if c == " " || c == "\t" || (newlines && (c == "\n" || c == "\r")) {
                    advance()
                } else if c == "#" {
                    while let ch = peek(), ch != "\n" {
                        advance()
                    }
                } else {
                    break
                }
            }
        }

        private mutating func expectEndOfLineOrEOF() throws {
            skipWhitespaceAndComments(newlines: false)
            if isAtEnd { return }
            if peek() == "\r" { advance() }
            if peek() == "\n" {
                advance()
                return
            }
            if !isAtEnd {
                throw TOMLParseError(line: line, message: "Unexpected trailing character '\(peek()!)'")
            }
        }

        mutating func parseDocument() throws -> [String: TOMLValue] {
            var root: [String: TOMLValue] = [:]
            var currentPath: [String] = []
            var currentArrayIndex: [Int: Int] = [:] // depth -> last array index for [[...]]

            while true {
                skipWhitespaceAndComments(newlines: true)
                if isAtEnd { break }

                if peek() == "[" {
                    if peek(1) == "[" {
                        advance(); advance()
                        let path = try parseKeyPath(stopAt: "]")
                        skipHorizontalWhitespace()
                        guard peek() == "]", peek(1) == "]" else {
                            throw TOMLParseError(line: line, message: "Expected ']]'")
                        }
                        advance(); advance()
                        try expectEndOfLineOrEOF()
                        try appendArrayTable(path: path, in: &root, arrayIndices: &currentArrayIndex)
                        currentPath = path
                    } else {
                        advance()
                        let path = try parseKeyPath(stopAt: "]")
                        skipHorizontalWhitespace()
                        guard peek() == "]" else {
                            throw TOMLParseError(line: line, message: "Expected ']'")
                        }
                        advance()
                        try expectEndOfLineOrEOF()
                        try ensureTable(path: path, in: &root, arrayIndices: currentArrayIndex)
                        currentPath = path
                    }
                } else {
                    let keyPath = try parseKeyPath(stopAt: "=")
                    skipHorizontalWhitespace()
                    guard peek() == "=" else {
                        throw TOMLParseError(line: line, message: "Expected '=' after key")
                    }
                    advance()
                    skipHorizontalWhitespace()
                    let val = try parseValue()
                    try expectEndOfLineOrEOF()
                    try setValue(val, at: currentPath + keyPath, in: &root, arrayIndices: currentArrayIndex)
                }
            }
            return root
        }

        private mutating func parseKeyPath(stopAt terminator: Character) throws -> [String] {
            var segments: [String] = []
            while true {
                skipHorizontalWhitespace()
                let seg = try parseKeySegment()
                segments.append(seg)
                skipHorizontalWhitespace()
                if peek() == "." {
                    advance()
                    continue
                }
                if peek() == terminator {
                    break
                }
                throw TOMLParseError(line: line, message: "Expected '.' or '\(terminator)' in key path")
            }
            return segments
        }

        private mutating func parseKeySegment() throws -> String {
            guard let c = peek() else {
                throw TOMLParseError(line: line, message: "Unexpected EOF while reading key")
            }
            if c == "\"" {
                return try parseBasicString(allowMultiline: false)
            }
            if c == "'" {
                return try parseLiteralString(allowMultiline: false)
            }
            var out = ""
            while let ch = peek(), isBareKeyChar(ch) {
                out.append(ch)
                advance()
            }
            if out.isEmpty {
                throw TOMLParseError(line: line, message: "Empty key segment near '\(c)'")
            }
            return out
        }

        private func isBareKeyChar(_ c: Character) -> Bool {
            ("A"..."Z").contains(c) || ("a"..."z").contains(c) || ("0"..."9").contains(c) || c == "_" || c == "-"
        }

        private mutating func parseValue() throws -> TOMLValue {
            skipHorizontalWhitespace()
            guard let c = peek() else {
                throw TOMLParseError(line: line, message: "Expected value")
            }
            switch c {
            case "\"":
                return .string(try parseBasicString(allowMultiline: true))
            case "'":
                return .string(try parseLiteralString(allowMultiline: true))
            case "[":
                return .array(try parseArray())
            case "{":
                return .table(try parseInlineTable())
            default:
                return try parseScalar()
            }
        }

        private mutating func parseBasicString(allowMultiline: Bool) throws -> String {
            let startLine = line
            guard peek() == "\"" else {
                throw TOMLParseError(line: line, message: "Expected '\"'")
            }
            if allowMultiline && peek(1) == "\"" && peek(2) == "\"" {
                advance(); advance(); advance()
                if peek() == "\r" { advance() }
                if peek() == "\n" { advance() }
                var out = ""
                while !isAtEnd {
                    if peek() == "\"" && peek(1) == "\"" && peek(2) == "\"" {
                        advance(); advance(); advance()
                        return out
                    }
                    if peek() == "\\" {
                        if let next = peek(1), (next == "\n" || next == "\r" || next == " " || next == "\t") {
                            advance() // '\'
                            while let c = peek(), c == " " || c == "\t" || c == "\n" || c == "\r" {
                                advance()
                            }
                        } else {
                            out.append(try parseEscape())
                        }
                    } else if let ch = advance() {
                        out.append(ch)
                    }
                }
                throw TOMLParseError(line: startLine, message: "Unterminated multiline basic string")
            } else {
                advance()
                var out = ""
                while let ch = peek() {
                    if ch == "\"" {
                        advance()
                        return out
                    }
                    if ch == "\n" || ch == "\r" {
                        throw TOMLParseError(line: line, message: "Newline in single-line string")
                    }
                    if ch == "\\" {
                        out.append(try parseEscape())
                    } else {
                        out.append(ch)
                        advance()
                    }
                }
                throw TOMLParseError(line: startLine, message: "Unterminated basic string")
            }
        }

        private mutating func parseEscape() throws -> Character {
            advance() // '\'
            guard let esc = advance() else {
                throw TOMLParseError(line: line, message: "Incomplete escape sequence")
            }
            switch esc {
            case "b": return "\u{08}"
            case "t": return "\t"
            case "n": return "\n"
            case "f": return "\u{0C}"
            case "r": return "\r"
            case "\"": return "\""
            case "\\": return "\\"
            case "u": return try parseUnicodeScalar(digits: 4)
            case "U": return try parseUnicodeScalar(digits: 8)
            default:
                throw TOMLParseError(line: line, message: "Invalid escape '\\\(esc)'")
            }
        }

        private mutating func parseUnicodeScalar(digits: Int) throws -> Character {
            var hex = ""
            for _ in 0..<digits {
                guard let ch = advance(), ch.isHexDigit else {
                    throw TOMLParseError(line: line, message: "Invalid unicode escape")
                }
                hex.append(ch)
            }
            guard let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) else {
                throw TOMLParseError(line: line, message: "Invalid unicode scalar 0x\(hex)")
            }
            return Character(scalar)
        }

        private mutating func parseLiteralString(allowMultiline: Bool) throws -> String {
            let startLine = line
            guard peek() == "'" else {
                throw TOMLParseError(line: line, message: "Expected '''")
            }
            if allowMultiline && peek(1) == "'" && peek(2) == "'" {
                advance(); advance(); advance()
                if peek() == "\r" { advance() }
                if peek() == "\n" { advance() }
                var out = ""
                while !isAtEnd {
                    if peek() == "'" && peek(1) == "'" && peek(2) == "'" {
                        advance(); advance(); advance()
                        return out
                    }
                    if let ch = advance() {
                        out.append(ch)
                    }
                }
                throw TOMLParseError(line: startLine, message: "Unterminated multiline literal string")
            } else {
                advance()
                var out = ""
                while let ch = peek() {
                    if ch == "'" {
                        advance()
                        return out
                    }
                    if ch == "\n" || ch == "\r" {
                        throw TOMLParseError(line: line, message: "Newline in literal string")
                    }
                    out.append(ch)
                    advance()
                }
                throw TOMLParseError(line: startLine, message: "Unterminated literal string")
            }
        }

        private mutating func parseArray() throws -> [TOMLValue] {
            let startLine = line
            advance() // '['
            var result: [TOMLValue] = []
            while true {
                skipWhitespaceAndComments(newlines: true)
                if isAtEnd {
                    throw TOMLParseError(line: startLine, message: "Unterminated array")
                }
                if peek() == "]" {
                    advance()
                    return result
                }
                let val = try parseValue()
                result.append(val)
                skipWhitespaceAndComments(newlines: true)
                if peek() == "," {
                    advance()
                    continue
                }
                if peek() == "]" {
                    advance()
                    return result
                }
                throw TOMLParseError(line: line, message: "Expected ',' or ']' in array")
            }
        }

        private mutating func parseInlineTable() throws -> [String: TOMLValue] {
            let startLine = line
            advance() // '{'
            var result: [String: TOMLValue] = [:]
            skipHorizontalWhitespace()
            if peek() == "}" {
                advance()
                return result
            }
            while true {
                skipHorizontalWhitespace()
                let keyPath = try parseKeyPath(stopAt: "=")
                skipHorizontalWhitespace()
                guard peek() == "=" else {
                    throw TOMLParseError(line: line, message: "Expected '=' in inline table")
                }
                advance()
                skipHorizontalWhitespace()
                let val = try parseValue()
                try insertNested(val, at: keyPath, into: &result)
                skipHorizontalWhitespace()
                if peek() == "," {
                    advance()
                    continue
                }
                if peek() == "}" {
                    advance()
                    return result
                }
                if isAtEnd {
                    throw TOMLParseError(line: startLine, message: "Unterminated inline table")
                }
                throw TOMLParseError(line: line, message: "Expected ',' or '}' in inline table")
            }
        }

        private mutating func parseScalar() throws -> TOMLValue {
            var token = ""
            while let c = peek() {
                if c == " " || c == "\t" || c == "\n" || c == "\r" || c == "#" || c == "," || c == "]" || c == "}" {
                    break
                }
                token.append(c)
                advance()
            }
            if token == "true" { return .bool(true) }
            if token == "false" { return .bool(false) }
            if token == "inf" || token == "+inf" { return .double(.infinity) }
            if token == "-inf" { return .double(-.infinity) }
            if token == "nan" || token == "+nan" || token == "-nan" { return .double(.nan) }

            let cleaned = token.replacingOccurrences(of: "_", with: "")
            if cleaned.hasPrefix("0x"), let v = Int64(cleaned.dropFirst(2), radix: 16) {
                return .int(v)
            }
            if cleaned.hasPrefix("0o"), let v = Int64(cleaned.dropFirst(2), radix: 8) {
                return .int(v)
            }
            if cleaned.hasPrefix("0b"), let v = Int64(cleaned.dropFirst(2), radix: 2) {
                return .int(v)
            }
            if !cleaned.contains(".") && !cleaned.contains("e") && !cleaned.contains("E") {
                if let i = Int64(cleaned, radix: 10) {
                    return .int(i)
                }
            }
            if let d = Double(cleaned) {
                return .double(d)
            }
            throw TOMLParseError(line: line, message: "Unrecognized TOML value '\(token)'")
        }

        // MARK: - Table Insertion Helpers

        private func insertNested(_ value: TOMLValue, at path: [String], into table: inout [String: TOMLValue]) throws {
            guard let head = path.first else { return }
            if path.count == 1 {
                if table[head] != nil {
                    throw TOMLParseError(line: line, message: "Duplicate key '\(head)'")
                }
                table[head] = value
                return
            }
            var sub = table[head]?.tableValue ?? [:]
            if table[head] != nil && table[head]?.tableValue == nil {
                throw TOMLParseError(line: line, message: "Key '\(head)' is not a table")
            }
            try insertNested(value, at: Array(path.dropFirst()), into: &sub)
            table[head] = .table(sub)
        }

        private func ensureTable(path: [String], in root: inout [String: TOMLValue], arrayIndices: [Int: Int]) throws {
            try mutatePath(path, depth: 0, in: &root, arrayIndices: arrayIndices) { _ in }
        }

        private func setValue(_ value: TOMLValue, at path: [String], in root: inout [String: TOMLValue], arrayIndices: [Int: Int]) throws {
            guard !path.isEmpty else { return }
            let parent = Array(path.dropLast())
            let key = path.last!
            try mutatePath(parent, depth: 0, in: &root, arrayIndices: arrayIndices) { table in
                if table[key] != nil {
                    throw TOMLParseError(line: line, message: "Duplicate key '\(key)'")
                }
                table[key] = value
            }
        }

        private func appendArrayTable(path: [String], in root: inout [String: TOMLValue], arrayIndices: inout [Int: Int]) throws {
            guard !path.isEmpty else { return }
            let parent = Array(path.dropLast())
            let key = path.last!
            let targetDepth = path.count - 1
            try mutatePath(parent, depth: 0, in: &root, arrayIndices: arrayIndices) { table in
                var arr: [TOMLValue]
                if let existing = table[key] {
                    guard case .array(let a) = existing else {
                        throw TOMLParseError(line: line, message: "Key '\(key)' is not an array of tables")
                    }
                    arr = a
                } else {
                    arr = []
                }
                arr.append(.table([:]))
                table[key] = .array(arr)
                arrayIndices[targetDepth] = arr.count - 1
            }
        }

        private func mutatePath(
            _ path: [String],
            depth: Int,
            in table: inout [String: TOMLValue],
            arrayIndices: [Int: Int],
            body: (inout [String: TOMLValue]) throws -> Void
        ) throws {
            if depth == path.count {
                try body(&table)
                return
            }
            let key = path[depth]
            if case .array(var arr) = table[key] {
                let idx = arrayIndices[depth] ?? (arr.count - 1)
                guard idx >= 0 && idx < arr.count, case .table(var sub) = arr[idx] else {
                    throw TOMLParseError(line: line, message: "Invalid array-of-tables index for '\(key)'")
                }
                try mutatePath(path, depth: depth + 1, in: &sub, arrayIndices: arrayIndices, body: body)
                arr[idx] = .table(sub)
                table[key] = .array(arr)
            } else if case .table(var sub)? = table[key] {
                try mutatePath(path, depth: depth + 1, in: &sub, arrayIndices: arrayIndices, body: body)
                table[key] = .table(sub)
            } else if table[key] == nil {
                var sub: [String: TOMLValue] = [:]
                try mutatePath(path, depth: depth + 1, in: &sub, arrayIndices: arrayIndices, body: body)
                table[key] = .table(sub)
            } else {
                throw TOMLParseError(line: line, message: "Key '\(key)' is not a table")
            }
        }
    }
}

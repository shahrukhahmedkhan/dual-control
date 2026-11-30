import Foundation

/// D16: "Connect Claude Desktop" as text. Adds or replaces only `mcpServers.dual-control` in Claude Desktop's config
/// and keeps every other byte, so other servers, their keys and the owner's formatting are untouched. A file that is
/// not plain JSON, or that is ambiguous (a key twice), is refused, never rewritten. The file itself is read and
/// written by `ClaudeDesktopConfigFile` in DualControlSandbox, as the owner, from the owner's window only.
public enum ClaudeDesktopConfig {
    /// The server's key in `mcpServers`.
    public static let serverKey = "dual-control"
    /// The key holding the servers.
    public static let serversKey = "mcpServers"
    /// The config file's name.
    public static let fileName = "claude_desktop_config.json"

    /// The config file for the owner whose home is `home`.
    public static func path(home: String) -> String {
        home + "/Library/Application Support/Claude/" + fileName
    }

    /// The backup's name for a connect on `date`: `claude_desktop_config.json.bak-<yyyy-MM-dd>`.
    public static func backupName(date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        let text = [day.year ?? 0, day.month ?? 0, day.day ?? 0].enumerated().map { index, value in
            let digits = String(value)
            return String(repeating: "0", count: max(0, (index == 0 ? 4 : 2) - digits.count)) + digits
        }
        return fileName + ".bak-" + text.joined(separator: "-")
    }

    /// Why a config cannot be connected.
    public enum Error: Swift.Error, Equatable {
        /// The text is not plain JSON (no comments, no trailing commas) or nests too deeply.
        case notJSON
        /// The top level is not an object.
        case notAnObject
        /// `mcpServers` is there but not an object.
        case serversNotAnObject
        /// A key appears twice, so it is unclear which one Claude Desktop uses.
        case duplicateKey(String)
        /// The shim path is not absolute or contains NUL.
        case badShimPath

        /// What the owner sees, with the fix.
        public var message: String {
            switch self {
            case .notJSON, .notAnObject:
                "Claude Desktop's config is not valid JSON, so Dual Control leaves it alone. Fix or remove the file, "
                    + "then click Connect again."
            case .serversNotAnObject:
                "In Claude Desktop's config, \"mcpServers\" is not an object. Fix it, then click Connect again."
            case .duplicateKey(let key):
                "Claude Desktop's config has the key \"\(key)\" twice. Remove one, then click Connect again."
            case .badShimPath:
                "The shim's path cannot be used. Reinstall Dual Control in Applications."
            }
        }
    }

    /// What the config says about Dual Control before a connect.
    public enum State: Sendable, Equatable {
        /// No `dual-control` entry (or no file).
        case missing
        /// The entry runs this shim and nothing else.
        case connected
        /// The entry runs another program: its command, if it has a string one.
        case pointsElsewhere(String?)
        /// The entry runs this shim, but with arguments or other settings.
        case differs
    }

    /// One connect: the new text and what changed.
    public struct Edit: Sendable, Equatable {
        /// The text before.
        public let original: String
        /// The text after; equal to `original` if nothing changes.
        public let updated: String
        /// The UTF-8 byte range of `original` that was replaced.
        public let range: Range<Int>
        /// What was put in its place.
        public let replacement: String
        /// The entry before.
        public let before: State
        /// Only the `dual-control` entry's lines, old ones with `-`, new ones with `+`. Never other servers, which
        /// may hold keys.
        public let diff: [String]

        /// True if the file must be written.
        public var changes: Bool { updated != original }
        /// True if Claude Desktop must restart to start this shim: only when the entry actually changed.
        public var needsRestart: Bool { changes }
    }

    /// The entry's state in `text` (`nil`: no file).
    public static func state(of text: String?, shim: String) throws(Error) -> State {
        try connect(text, shim: shim).before
    }

    /// `text` (`nil`: no file) with `mcpServers.dual-control` set to run `shim` with no arguments.
    public static func connect(_ text: String?, shim: String) throws(Error) -> Edit {
        guard shim.hasPrefix("/"), !shim.utf8.contains(0) else { throw .badShimPath }
        let original = text ?? ""
        let bytes = Array(original.utf8)
        guard bytes.contains(where: { !JSONScanner.isSpace($0) }) else {
            let updated = "{\n" + member(indent: "  ", unit: "  ", shim: shim, serversWrapped: true) + "\n}\n"
            return Edit(
                original: original,
                updated: updated,
                range: 0..<bytes.count,
                replacement: updated,
                before: .missing,
                diff: lines(of: entryValue(indent: "", unit: "  ", shim: shim)).map { "+ " + $0 }
            )
        }
        var scanner = JSONScanner(bytes)
        let root: JSONScanner.Value
        do { root = try scanner.document() } catch { throw .notJSON }
        guard case .object(let topMembers) = root.kind else { throw .notAnObject }
        let unit = indentUnit(bytes, root: root)

        let servers = try unique(topMembers, serversKey)
        guard let servers else {
            // No servers yet: `"mcpServers": {"dual-control": …}` goes in as the first member.
            let insert = try insertion(into: root, bytes: bytes, unit: unit, shim: shim, serversWrapped: true)
            return edit(original, bytes, insert, before: .missing, oldEntry: nil, shim: shim, unit: unit)
        }
        guard case .object(let serverMembers) = servers.value.kind else { throw .serversNotAnObject }
        guard let current = try unique(serverMembers, serverKey) else {
            let insert = try insertion(into: servers.value, bytes: bytes, unit: unit, shim: shim, serversWrapped: false)
            return edit(original, bytes, insert, before: .missing, oldEntry: nil, shim: shim, unit: unit)
        }

        let before = state(of: current.value, shim: shim)
        let oldText = String(decoding: bytes[current.value.range], as: UTF8.self)
        if before == .connected {
            return Edit(
                original: original,
                updated: original,
                range: current.value.range,
                replacement: oldText,
                before: .connected,
                diff: []
            )
        }
        let indent = lineIndent(bytes, at: current.keyRange.lowerBound)
        let replacement = entryValue(indent: indent, unit: unit, shim: shim)
        return edit(
            original,
            bytes,
            (current.value.range, replacement),
            before: before,
            oldEntry: oldText,
            shim: shim,
            unit: unit
        )
    }

    /// D19: `text` (`nil`: no file) without `mcpServers.dual-control`, whatever it runs. Every other byte is kept;
    /// an `mcpServers` left empty stays as `{}`. `before` is `.missing`, or `.pointsElsewhere` with the entry's
    /// command.
    public static func disconnect(_ text: String?) throws(Error) -> Edit {
        let original = text ?? ""
        let bytes = Array(original.utf8)
        let unchanged = Edit(
            original: original,
            updated: original,
            range: 0..<0,
            replacement: "",
            before: .missing,
            diff: []
        )
        guard bytes.contains(where: { !JSONScanner.isSpace($0) }) else { return unchanged }
        var scanner = JSONScanner(bytes)
        let root: JSONScanner.Value
        do { root = try scanner.document() } catch { throw .notJSON }
        guard case .object(let topMembers) = root.kind else { throw .notAnObject }
        guard let servers = try unique(topMembers, serversKey) else { return unchanged }
        guard case .object(let members) = servers.value.kind else { throw .serversNotAnObject }
        guard let current = try unique(members, serverKey),
            let index = members.firstIndex(where: { $0.key == serverKey })
        else { return unchanged }

        // The member, with the comma and space that tie it to a neighbour.
        let range: Range<Int>
        if members.count == 1 {
            range = (servers.value.range.lowerBound + 1)..<(servers.value.range.upperBound - 1)
        } else if index + 1 < members.count {
            range = current.keyRange.lowerBound..<members[index + 1].keyRange.lowerBound
        } else {
            range = members[index - 1].value.range.upperBound..<current.value.range.upperBound
        }
        let updated = String(
            decoding: Array(bytes[..<range.lowerBound]) + Array(bytes[range.upperBound...]),
            as: UTF8.self
        )
        var command: String?
        if case .object(let fields) = current.value.kind, let field = fields.first(where: { $0.key == "command" }),
            case .string(let text) = field.value.kind
        {
            command = text
        }
        let oldText = quoted(serverKey) + ": " + String(decoding: bytes[current.value.range], as: UTF8.self)
        return Edit(
            original: original,
            updated: updated,
            range: range,
            replacement: "",
            before: .pointsElsewhere(command),
            diff: lines(of: oldText).map { "- " + $0 }
        )
    }

    // MARK: - Building the edit

    private static func edit(
        _ original: String,
        _ bytes: [UInt8],
        _ change: (range: Range<Int>, text: String),
        before: State,
        oldEntry: String?,
        shim: String,
        unit: String
    ) -> Edit {
        let updated = String(
            decoding: Array(bytes[..<change.range.lowerBound]) + Array(change.text.utf8)
                + Array(bytes[change.range.upperBound...]),
            as: UTF8.self
        )
        let removed = oldEntry.map { lines(of: $0).map { "- " + $0 } } ?? []
        let added = lines(of: entryValue(indent: "", unit: unit, shim: shim)).map { "+ " + $0 }
        return Edit(
            original: original,
            updated: updated,
            range: change.range,
            replacement: change.text,
            before: before,
            diff: removed + added
        )
    }

    /// Where and what to insert so `object` gets our member first. A non-empty object keeps all its bytes; an empty
    /// one has its inside (only whitespace) replaced.
    private static func insertion(
        into object: JSONScanner.Value,
        bytes: [UInt8],
        unit: String,
        shim: String,
        serversWrapped: Bool
    ) throws(Error) -> (range: Range<Int>, text: String) {
        guard case .object(let members) = object.kind else { throw .notAnObject }
        let open = object.range.lowerBound
        let close = object.range.upperBound - 1
        if let first = members.first {
            let start = first.keyRange.lowerBound
            let multiline = bytes[(open + 1)..<start].contains(UInt8(ascii: "\n"))
            let indent = multiline ? lineIndent(bytes, at: start) : ""
            let text =
                member(indent: indent, unit: unit, shim: shim, serversWrapped: serversWrapped, leading: false)
                + "," + (multiline ? "\n" + indent : " ")
            return (start..<start, text)
        }
        let outer = lineIndent(bytes, at: open)
        let indent = outer + unit
        let text = "\n" + member(indent: indent, unit: unit, shim: shim, serversWrapped: serversWrapped) + "\n" + outer
        return ((open + 1)..<close, text)
    }

    /// `"dual-control": {…}`, or `"mcpServers": {"dual-control": {…}}`, starting with `indent` unless `leading` is
    /// false (the insertion point already has it).
    private static func member(
        indent: String,
        unit: String,
        shim: String,
        serversWrapped: Bool,
        leading: Bool = true
    ) -> String {
        let start = leading ? indent : ""
        guard serversWrapped else {
            return start + quoted(serverKey) + ": " + entryValue(indent: indent, unit: unit, shim: shim)
        }
        let inner = indent + unit
        return start + quoted(serversKey) + ": {\n" + inner + quoted(serverKey) + ": "
            + entryValue(indent: inner, unit: unit, shim: shim) + "\n" + indent + "}"
    }

    /// `{"command": shim, "args": []}`, laid out for a member indented by `indent`.
    static func entryValue(indent: String, unit: String, shim: String) -> String {
        let inner = indent + unit
        return "{\n" + inner + quoted("command") + ": " + quoted(shim) + ",\n" + inner + quoted("args") + ": []\n"
            + indent + "}"
    }

    private static func state(of value: JSONScanner.Value, shim: String) -> State {
        guard case .object(let members) = value.kind else { return .pointsElsewhere(nil) }
        var command: String?
        var argsEmpty = false
        for member in members {
            switch member.key {
            case "command": if case .string(let text) = member.value.kind { command = text }
            case "args": if case .array(let items) = member.value.kind { argsEmpty = items.isEmpty }
            default: break
            }
        }
        guard command == shim else { return .pointsElsewhere(command) }
        return members.count == 2 && argsEmpty && Set(members.map(\.key)) == ["command", "args"] ? .connected : .differs
    }

    /// The one member named `key`, `nil` if there is none.
    private static func unique(_ members: [JSONScanner.Member], _ key: String) throws(Error) -> JSONScanner.Member? {
        let found = members.filter { $0.key == key }
        guard found.count <= 1 else { throw .duplicateKey(key) }
        return found.first
    }

    // MARK: - Layout

    /// The whitespace at the start of the line holding byte `index`.
    private static func lineIndent(_ bytes: [UInt8], at index: Int) -> String {
        var start = index
        while start > 0, bytes[start - 1] != UInt8(ascii: "\n") { start -= 1 }
        var end = start
        while end < index, bytes[end] == UInt8(ascii: " ") || bytes[end] == UInt8(ascii: "\t") { end += 1 }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    /// The file's indent step: the indent of the top object's first member, if it starts its own line; two spaces
    /// otherwise (what Claude Desktop writes).
    private static func indentUnit(_ bytes: [UInt8], root: JSONScanner.Value) -> String {
        guard case .object(let members) = root.kind, let first = members.first,
            bytes[root.range.lowerBound..<first.keyRange.lowerBound].contains(UInt8(ascii: "\n"))
        else { return "  " }
        let indent = lineIndent(bytes, at: first.keyRange.lowerBound)
        return indent.isEmpty || indent.count > 8 ? "  " : indent
    }

    private static func lines(of text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    /// `text` as a JSON string.
    static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

/// A strict JSON (RFC 8259) reader that keeps where each value sits, so one member can be replaced without touching
/// any other byte. No comments, trailing commas, BOM, NaN or lone surrogates.
struct JSONScanner {
    struct Member {
        /// The key, unescaped.
        let key: String
        /// The key's bytes, quotes included.
        let keyRange: Range<Int>
        let value: Value
    }

    struct Value {
        enum Kind {
            case object([Member])
            case array([Value])
            case string(String)
            case other
        }

        let kind: Kind
        /// The value's bytes.
        let range: Range<Int>
    }

    struct Invalid: Error {}

    /// How deeply arrays and objects may nest.
    static let maxDepth = 256

    private let bytes: [UInt8]
    private var index = 0
    private var depth = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// The single value making up the whole text.
    mutating func document() throws(Invalid) -> Value {
        skipSpace()
        let value = try self.value()
        skipSpace()
        guard index == bytes.count else { throw Invalid() }
        return value
    }

    private mutating func skipSpace() {
        while index < bytes.count, Self.isSpace(bytes[index]) { index += 1 }
    }

    private func peek() -> UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func expect(_ byte: UInt8) throws(Invalid) {
        guard peek() == byte else { throw Invalid() }
        index += 1
    }

    private mutating func value() throws(Invalid) -> Value {
        let start = index
        switch peek() {
        case UInt8(ascii: "{"): return try object()
        case UInt8(ascii: "["): return try array()
        case UInt8(ascii: "\""): return Value(kind: .string(try string()), range: start..<index)
        case UInt8(ascii: "t"): try literal("true")
        case UInt8(ascii: "f"): try literal("false")
        case UInt8(ascii: "n"): try literal("null")
        default: try number()
        }
        return Value(kind: .other, range: start..<index)
    }

    private mutating func nest() throws(Invalid) {
        depth += 1
        guard depth <= Self.maxDepth else { throw Invalid() }
    }

    private mutating func object() throws(Invalid) -> Value {
        let start = index
        try nest()
        index += 1
        var members: [Member] = []
        skipSpace()
        if peek() == UInt8(ascii: "}") {
            index += 1
            depth -= 1
            return Value(kind: .object([]), range: start..<index)
        }
        while true {
            skipSpace()
            let keyStart = index
            let key = try string()
            let keyRange = keyStart..<index
            skipSpace()
            try expect(UInt8(ascii: ":"))
            skipSpace()
            members.append(Member(key: key, keyRange: keyRange, value: try value()))
            skipSpace()
            if peek() == UInt8(ascii: ",") {
                index += 1
                continue
            }
            try expect(UInt8(ascii: "}"))
            depth -= 1
            return Value(kind: .object(members), range: start..<index)
        }
    }

    private mutating func array() throws(Invalid) -> Value {
        let start = index
        try nest()
        index += 1
        var items: [Value] = []
        skipSpace()
        if peek() == UInt8(ascii: "]") {
            index += 1
            depth -= 1
            return Value(kind: .array([]), range: start..<index)
        }
        while true {
            skipSpace()
            items.append(try value())
            skipSpace()
            if peek() == UInt8(ascii: ",") {
                index += 1
                continue
            }
            try expect(UInt8(ascii: "]"))
            depth -= 1
            return Value(kind: .array(items), range: start..<index)
        }
    }

    private mutating func literal(_ word: String) throws(Invalid) {
        for byte in word.utf8 { try expect(byte) }
    }

    private mutating func number() throws(Invalid) {
        func digits() throws(Invalid) {
            guard let byte = peek(), (0x30...0x39).contains(byte) else { throw Invalid() }
            while let byte = peek(), (0x30...0x39).contains(byte) { index += 1 }
        }
        if peek() == UInt8(ascii: "-") { index += 1 }
        if peek() == UInt8(ascii: "0") {
            index += 1
        } else {
            try digits()
        }
        if peek() == UInt8(ascii: ".") {
            index += 1
            try digits()
        }
        if peek() == UInt8(ascii: "e") || peek() == UInt8(ascii: "E") {
            index += 1
            if peek() == UInt8(ascii: "+") || peek() == UInt8(ascii: "-") { index += 1 }
            try digits()
        }
    }

    private mutating func string() throws(Invalid) -> String {
        try expect(UInt8(ascii: "\""))
        var scalars = String.UnicodeScalarView()
        var run = index
        func flush(_ end: Int) throws(Invalid) {
            guard let text = String(bytes: bytes[run..<end], encoding: .utf8) else { throw Invalid() }
            scalars.append(contentsOf: text.unicodeScalars)
        }
        while true {
            guard let byte = peek() else { throw Invalid() }
            switch byte {
            case UInt8(ascii: "\""):
                try flush(index)
                index += 1
                return String(scalars)
            case UInt8(ascii: "\\"):
                try flush(index)
                index += 1
                scalars.append(try escape())
                run = index
            case 0x00..<0x20:
                throw Invalid()
            default:
                index += 1
            }
        }
    }

    private mutating func escape() throws(Invalid) -> Unicode.Scalar {
        guard let byte = peek() else { throw Invalid() }
        index += 1
        switch byte {
        case UInt8(ascii: "\""): return "\""
        case UInt8(ascii: "\\"): return "\\"
        case UInt8(ascii: "/"): return "/"
        case UInt8(ascii: "b"): return "\u{08}"
        case UInt8(ascii: "f"): return "\u{0C}"
        case UInt8(ascii: "n"): return "\n"
        case UInt8(ascii: "r"): return "\r"
        case UInt8(ascii: "t"): return "\t"
        case UInt8(ascii: "u"):
            let high = try hex4()
            if (0xD800..<0xDC00).contains(high) {
                try expect(UInt8(ascii: "\\"))
                try expect(UInt8(ascii: "u"))
                let low = try hex4()
                guard (0xDC00..<0xE000).contains(low),
                    let scalar = Unicode.Scalar(0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00))
                else { throw Invalid() }
                return scalar
            }
            guard let scalar = Unicode.Scalar(high) else { throw Invalid() }
            return scalar
        default: throw Invalid()
        }
    }

    private mutating func hex4() throws(Invalid) -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<4 {
            guard let byte = peek(), let digit = Self.hexValue(byte) else { throw Invalid() }
            value = value << 4 | digit
            index += 1
        }
        return value
    }

    private static func hexValue(_ byte: UInt8) -> UInt32? {
        switch byte {
        case 0x30...0x39: UInt32(byte - 0x30)
        case 0x41...0x46: UInt32(byte - 0x41 + 10)
        case 0x61...0x66: UInt32(byte - 0x61 + 10)
        default: nil
        }
    }
}

import NewCodable

/// How an ``RPCStream`` travels over HTTP, as [JSON Lines](https://jsonlines.org): one JSON object
/// per line, each ended by `\n`.
///
/// - `{"v":<value>}`: the next value
/// - `{"end":true}`: the stream ended; without it, a body that stops means the connection broke
/// - `{"e":{"code":…,"message":…}}`: the stream failed
/// - `{}`: a heartbeat that keeps idle connections open
///
/// Lines of other shapes are skipped, so later versions can add their own.
enum JSONLines {
    /// The type JSON Lines suggests; not yet registered.
    static let contentType = "application/jsonl"

    enum Frame {
        /// The value's bytes within the line.
        case element(Range<Int>)
        case end
        case failure(RPCError)
        case skipped
    }

    static func frame(_ line: Span<UInt8>) -> Frame {
        if line.count >= elementPrefix.count + 1, line.hasPrefix(elementPrefix), line[line.count - 1] == .closeBrace {
            return .element(elementPrefix.count..<line.count - 1)
        }
        if line.hasPrefix(endPrefix) { return .end }
        if line.count >= failurePrefix.count + 1, line.hasPrefix(failurePrefix), line[line.count - 1] == .closeBrace {
            return .failure(RPCError(json: line.extracting(failurePrefix.count..<line.count - 1)) ?? .malformedResponse)
        }
        return .skipped
    }

    /// Replaces `line` with the line for `value`.
    static func element(_ value: Span<UInt8>, into line: inout [UInt8]) {
        line.removeAll(keepingCapacity: true)
        line.append(contentsOf: elementPrefix)
        line.append(copying: value)
        line.append(.closeBrace)
        line.append(.newline)
    }

    /// Replaces `line` with the end line.
    static func end(into line: inout [UInt8]) {
        line.removeAll(keepingCapacity: true)
        line.append(contentsOf: endLine)
    }

    /// Replaces `line` with the line for `error`.
    static func failure(_ error: RPCError, into line: inout [UInt8]) {
        line.removeAll(keepingCapacity: true)
        line.append(contentsOf: failurePrefix)
        let json = error.json
        line.append(copying: json.span)
        line.append(.closeBrace)
        line.append(.newline)
    }

    static let heartbeat = Array("{}\n".utf8)

    private static let elementPrefix = Array(#"{"v":"#.utf8)
    private static let endPrefix = Array(#"{"end":"#.utf8)
    private static let endLine = Array(#"{"end":true}"#.utf8) + [.newline]
    private static let failurePrefix = Array(#"{"e":"#.utf8)

    /// Gathers a body's chunks and splits them into lines.
    struct Lines {
        /// Read into by the body reader.
        var bytes: [UInt8] = []
        /// Where the next line starts.
        private var start = 0
        /// Where to look for the next line break.
        private var scanned = 0

        /// Lends the next whole line, without its line break, to `body`. Returns `nil` while no whole
        /// line is buffered.
        mutating func next<Return>(_ body: (Span<UInt8>) throws -> Return) rethrows -> Return? {
            guard let newline = bytes[scanned...].firstIndex(of: .newline) else {
                scanned = bytes.count
                return nil
            }
            var end = newline
            if end > start, bytes[end - 1] == .carriageReturn { end -= 1 }
            let line = start..<end
            start = newline + 1
            scanned = start
            return try body(bytes.span.extracting(line))
        }

        /// Drops the lines already read.
        mutating func removeRead() {
            bytes.removeSubrange(..<start)
            scanned -= start
            start = 0
        }
    }
}

extension Span<UInt8> {
    fileprivate func hasPrefix(_ prefix: [UInt8]) -> Bool {
        guard count >= prefix.count else { return false }
        for index in prefix.indices where self[index] != prefix[index] { return false }
        return true
    }
}

extension [UInt8] {
    init(copying bytes: Span<UInt8>) {
        self.init(capacity: bytes.count) { output in
            for index in bytes.indices { output.append(bytes[index]) }
        }
    }

    mutating func append(copying bytes: Span<UInt8>) {
        reserveCapacity(count + bytes.count)
        for index in bytes.indices { append(bytes[index]) }
    }
}

extension UInt8 {
    fileprivate static let closeBrace = UInt8(ascii: "}")
    fileprivate static let newline = UInt8(ascii: "\n")
    fileprivate static let carriageReturn = UInt8(ascii: "\r")
}

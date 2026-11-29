import NewCodable

/// How an ``RPCStream`` travels over HTTP, as [JSON Lines](https://jsonlines.org): one JSON value
/// per line, each ended by `\n`.
///
/// - `[<value>]`: the next value, in an array of one, so any value can be told from the lines below
/// - `[]`: a heartbeat that keeps idle connections open
/// - `null`: the stream ended
/// - `{"code":…,"message":…}`: the stream failed, with the same JSON as a failed call's body
///
/// A stream ends with exactly one `null` or failure line; a body that stops before one means the
/// connection broke. Any other line fails the stream: a later format would be asked for through
/// `Accept`, so a reader never meets a line it doesn't know.
///
/// A value's line is the value as every transport carries a stream's values, so it is written and
/// read as it is, and decoded in one pass.
enum JSONLines {
    /// The type JSON Lines suggests; not yet registered.
    static let contentType = "application/jsonl"

    enum Frame {
        /// The line is the value, as `[<value>]`.
        case value
        case heartbeat
        case end
        case failure(RPCError)
    }

    /// What `line` says, told apart by its first byte. `nil` for a line that isn't a frame. A
    /// value's line is only checked when it is decoded.
    static func frame(_ line: Span<UInt8>) -> Frame? {
        switch line.firstNonWhitespace {
        case .openBracket?: line.isEmptyJSONArray ? .heartbeat : .value
        case .openBrace?: RPCError(json: line).map { .failure($0) }
        default: line.isJSONNull ? .end : nil
        }
    }

    /// The line for a value, which a stream lends as `[<value>]`.
    static func line(of value: consuming GrowableEncodingBytes) -> GrowableEncodingBytes {
        var line = value
        line.append(.newline)
        return line
    }

    /// The line a failed stream ends with.
    static func line(of error: RPCError) -> GrowableEncodingBytes {
        line(of: error.json)
    }

    /// The line a stream ends with.
    static func endLine() -> GrowableEncodingBytes {
        GrowableEncodingBytes(copying: "null\n".utf8Span.span)
    }

    static let heartbeat = "[]\n"

    /// Splits a body's chunks into lines, and lends each in place: straight from the chunk while
    /// nothing is kept over, and otherwise from the bytes kept over from earlier chunks.
    struct Lines: ~Copyable {
        /// Lines not yet lent, and the start of a line a chunk cut off.
        private var kept = UniqueArray<UInt8>()
        /// Where the next kept line starts.
        private var start = 0
        /// Where to look on for the next line break, so no byte is scanned twice.
        private var scanned = 0

        /// Lends the next whole kept line, without its `\n`, to `body`. Returns `nil` while none
        /// is kept.
        mutating func next<Return>(_ body: (Span<UInt8>) throws -> Return) rethrows -> Return? {
            let buffer = kept.span
            var newline = scanned
            while newline < buffer.count, buffer[newline] != .newline { newline += 1 }
            guard newline < buffer.count else {
                scanned = newline
                return nil
            }
            let line = start..<newline
            start = newline + 1
            scanned = start
            return try body(buffer.extracting(line))
        }

        /// Takes in the next chunk. While nothing is kept over, lends the chunk's first whole line
        /// to `body` from the chunk itself and keeps the rest. Otherwise keeps the whole chunk and
        /// returns `nil`, for ``next(_:)`` to lend its lines.
        mutating func next<Return>(in chunk: Span<UInt8>, _ body: (Span<UInt8>) throws -> Return) rethrows -> Return? {
            guard start == kept.count else {
                removeLent()
                kept.append(copying: chunk)
                return nil
            }
            kept.removeAll()
            start = 0
            var newline = 0
            while newline < chunk.count, chunk[newline] != .newline { newline += 1 }
            guard newline < chunk.count else {
                kept.append(copying: chunk)
                scanned = kept.count
                return nil
            }
            kept.append(copying: chunk.extracting(droppingFirst: newline + 1))
            scanned = 0
            return try body(chunk.extracting(first: newline))
        }

        /// Drops the lines already lent, so a chunk is kept after the line it continues.
        private mutating func removeLent() {
            guard start > 0 else { return }
            kept.removeSubrange(0..<start)
            scanned -= start
            start = 0
        }
    }
}

extension UInt8 {
    fileprivate static let newline = UInt8(ascii: "\n")
}

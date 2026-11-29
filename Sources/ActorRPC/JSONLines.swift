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
/// The server writes each ``JSONLine``, and the client reads them with ``JSONLinesReader``.
enum JSONLines {
    /// The type JSON Lines suggests; not yet registered.
    static let contentType = "application/jsonl"
}

// MARK: - Writing

/// A line of a stream's JSON Lines, as the server writes it.
enum JSONLine: ~Copyable, Sendable {
    /// The next value, as `[<value>]`: the way a stream hands its values to every transport.
    case value(GrowableEncodingBytes)
    case heartbeat
    case end
    case failure(RPCError)

    /// Lends the line, `\n` included, to `chunk`.
    consuming func write(to chunk: (Span<UInt8>) async throws -> Void) async throws {
        switch consume self {
        case .value(let json):
            var line = json
            line.append(.newline)
            try await chunk(line.span)
        case .heartbeat:
            try await chunk("[]\n".utf8Span.span)
        case .end:
            try await chunk("null\n".utf8Span.span)
        case .failure(let error):
            var line = error.json
            line.append(.newline)
            try await chunk(line.span)
        }
    }
}

// MARK: - Reading

/// Reads a stream's values from its JSON Lines as the body arrives, and lends each value's line,
/// `[<value>]`, in place. Skips heartbeats, throws what a failure line says, and throws
/// ``RPCError/interruptedStream`` for a body that stops before the stream ends.
struct JSONLinesReader<Body: RPCBodyReader & ~Copyable>: RPCReplyReader, ~Copyable {
    private var body: Body
    private var lines = LineSplitter()
    private var bodyEnded = false
    private var streamEnded = false

    init(_ body: consuming Body) {
        self.body = body
    }

    mutating func next(_ value: (Span<UInt8>) throws -> Void) async throws -> Bool {
        guard !streamEnded else { return false }
        while true {
            var frame = try lines.next { try Frame($0, lending: value) }
            if case nil = frame {
                guard !bodyEnded else { throw RPCError.interruptedStream }
                bodyEnded = try await !body.next { chunk in
                    frame = try lines.next(in: chunk) { try Frame($0, lending: value) }
                }
            }
            switch frame {
            case .value?:
                return true
            case .heartbeat?, nil:
                continue
            case .end?:
                try? await endStream()
                return false
            case .failure(let error)?:
                try? await endStream()
                throw error
            }
        }
    }

    /// Reads what follows the last line, so the request completes rather than being aborted. A
    /// connection that breaks meanwhile changes nothing: the stream is complete.
    private mutating func endStream() async throws {
        streamEnded = true
        while !bodyEnded {
            bodyEnded = try await !body.next { _ in }
        }
    }
}

/// What a line says, as the client reads it.
private enum Frame {
    /// The line is the value, as `[<value>]`; decoding it checks it.
    case value
    case heartbeat
    case end
    case failure(RPCError)

    /// Tells `line` apart by its first byte, and lends it to `value` if it is a value's line.
    init(_ line: Span<UInt8>, lending value: (Span<UInt8>) throws -> Void) throws {
        var json = JSONScanner(line)
        switch json.peek() {
        case .openBracket?:
            _ = json.skip(.openBracket)
            if json.skip(.closeBracket), json.isAtEnd() {
                self = .heartbeat
            } else {
                try value(line)
                self = .value
            }
        case .openBrace?:
            guard let error = RPCError(json: line) else { throw RPCError.malformedResponse }
            self = .failure(error)
        default:
            guard json.skipNull(), json.isAtEnd() else { throw RPCError.malformedResponse }
            self = .end
        }
    }
}

/// Splits a body's chunks into lines, and lends each in place: straight from the chunk while
/// nothing is kept over, and otherwise from the bytes kept over from earlier chunks.
private struct LineSplitter: ~Copyable {
    /// Lines not yet lent, and the start of a line a chunk cut off.
    private var kept = UniqueArray<UInt8>()
    /// Where the next kept line starts.
    private var start = 0
    /// Where to look on for the next line break, so no byte is scanned twice.
    private var scanned = 0

    /// Lends the next whole kept line, without its `\n`, to `body`. Returns `nil` while none is
    /// kept.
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

    /// Takes in the next chunk. While nothing is kept over, lends the chunk's first whole line to
    /// `body` from the chunk itself and keeps the rest. Otherwise keeps the whole chunk and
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

extension RPCError {
    static let interruptedStream = Self(.unavailable, "The stream ended before the server finished it.")
}

extension UInt8 {
    fileprivate static let newline = UInt8(ascii: "\n")
}

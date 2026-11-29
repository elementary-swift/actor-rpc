import NewCodable

/// Steps through a JSON array's elements, finding each one's bytes only when it is asked for, so
/// each can be decoded in place as its own type.
///
/// A stand-in until NewCodable can decode an array of differently typed elements one by one from a
/// decoder that outlives the call. It only finds the boundaries, and checks what follows each
/// element, so a malformed array fails at the element before the fault; the decoder validates the
/// elements.
struct JSONArrayCursor {
    private enum Position {
        case beforeArray
        case element(Int)
        case pastArray
    }

    private var position = Position.beforeArray

    /// The bytes of the next element of `array`, or `nil` past the last. `nil` for an array that
    /// is cut off or isn't one.
    mutating func next(in array: Span<UInt8>) -> Range<Int>?? {
        let start: Int
        switch position {
        case .pastArray:
            return .some(nil)
        case .element(let element):
            start = element
        case .beforeArray:
            let open = array.skippingWhitespace(from: 0)
            guard array.has(.openBracket, at: open) else { return nil }
            start = array.skippingWhitespace(from: open + 1)
            if array.has(.closeBracket, at: start) {
                guard array.skippingWhitespace(from: start + 1) == array.count else { return nil }
                position = .pastArray
                return .some(nil)
            }
        }
        guard let end = array.endOfValue(from: start) else { return nil }
        let separator = array.skippingWhitespace(from: end)
        if array.has(.comma, at: separator) {
            let next = array.skippingWhitespace(from: separator + 1)
            guard next < array.count, !array.has(.closeBracket, at: next) else { return nil }
            position = .element(next)
        } else if array.has(.closeBracket, at: separator),
            array.skippingWhitespace(from: separator + 1) == array.count
        {
            position = .pastArray
        } else {
            return nil
        }
        return start..<end
    }
}

extension Span<UInt8> {
    /// Whether it is `null`, give or take whitespace around it.
    var isJSONNull: Bool {
        let start = skippingWhitespace(from: 0)
        guard start + 4 <= count,
            self[start] == UInt8(ascii: "n"), self[start + 1] == UInt8(ascii: "u"),
            self[start + 2] == UInt8(ascii: "l"), self[start + 3] == UInt8(ascii: "l")
        else { return false }
        return skippingWhitespace(from: start + 4) == count
    }

    /// The first byte that isn't whitespace, which tells what kind of value it starts.
    var firstNonWhitespace: UInt8? {
        let start = skippingWhitespace(from: 0)
        return start < count ? self[start] : nil
    }

    /// Whether it is `[]`, give or take whitespace.
    var isEmptyJSONArray: Bool {
        let start = skippingWhitespace(from: 0)
        guard has(.openBracket, at: start) else { return false }
        let end = skippingWhitespace(from: start + 1)
        return has(.closeBracket, at: end) && skippingWhitespace(from: end + 1) == count
    }

    fileprivate func has(_ byte: UInt8, at position: Int) -> Bool {
        position < count && self[position] == byte
    }

    fileprivate func skippingWhitespace(from position: Int) -> Int {
        var position = position
        while position < count, self[position].isJSONWhitespace {
            position += 1
        }
        return position
    }

    /// The end of the value that starts at `start`. Brackets of either kind only count depth.
    fileprivate func endOfValue(from start: Int) -> Int? {
        var position = start
        var depth = 0
        while position < count {
            switch self[position] {
            case .quote:
                guard let end = endOfString(from: position) else { return nil }
                if depth == 0 { return end }
                position = end
                continue
            case .openBracket, .openBrace:
                depth += 1
            case .closeBracket, .closeBrace:
                if depth == 0 { return position > start ? position : nil }
                depth -= 1
                if depth == 0 { return position + 1 }
            case .comma where depth == 0:
                return position > start ? position : nil
            case let byte where depth == 0 && byte.isJSONWhitespace:
                return position
            default:
                break
            }
            position += 1
        }
        return nil
    }

    /// Just past the closing quote of the string whose opening quote is at `start`.
    private func endOfString(from start: Int) -> Int? {
        var position = start + 1
        while position < count {
            switch self[position] {
            case .quote: return position + 1
            case .backslash: position += 2
            default: position += 1
            }
        }
        return nil
    }
}

extension UInt8 {
    fileprivate static let quote = UInt8(ascii: "\"")
    fileprivate static let backslash = UInt8(ascii: "\\")
    static let comma = UInt8(ascii: ",")
    static let openBracket = UInt8(ascii: "[")
    static let closeBracket = UInt8(ascii: "]")
    static let openBrace = UInt8(ascii: "{")
    fileprivate static let closeBrace = UInt8(ascii: "}")

    fileprivate var isJSONWhitespace: Bool {
        self == 0x20 || self == 0x0A || self == 0x0D || self == 0x09
    }
}

extension [UInt8] {
    init(copying bytes: Span<UInt8>) {
        self.init(capacity: bytes.count) { output in
            for index in bytes.indices { output.append(bytes[index]) }
        }
    }
}

extension GrowableEncodingBytes {
    init(copying bytes: Span<UInt8>) {
        self.init(capacity: bytes.count)
        append(bytes.bytes)
    }
}

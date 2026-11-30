import ElementaryFlow
import ElementaryUI
import Shared

@View
struct ContentView {
    let hunt: any TreasureHunt
    var mapSize = 10

    @State var game: Game?
    /// Steps to the treasure from each cell dug so far.
    @State var dug: [Cell: Int] = [:]
    @State var revealed: Cell?
    @State var note = "Dig anywhere."
    @State var isBusy = true

    var body: some View {
        FlexColumn {
            Block(maxWidth: 600) {
                FlexColumn(gap: 36) {
                    IntroView()

                    Block {
                        FlexRow(justify: .spaceBetween, align: .center, gap: 8, wrap: .wrap) {
                            Chip(text: game?.name ?? "new game", fill: .gold)
                            Chip(text: "\(dug.count) \(dug.count == 1 ? "dig" : "digs")", fill: .paper)
                        }
                        Heading(note, tag: HTMLTag.h2.self)
                            .style(
                                .margin(t: 22, b: 22),
                                .textAlign(.center),
                                .fontFamily(.display),
                                .fontSize("clamp(1.4rem, 5vw, 2rem)"),
                                .fontWeight(.normal),
                                .lineHeight("1.05"),
                                .textTransform("uppercase")
                            )

                        FlexColumn(align: .center) {
                            MapView(size: mapSize, dug: dug, revealed: revealed, canDig: isPlaying) { dig($0) }
                        }

                        FlexRow(justify: .center, gap: 14, wrap: .wrap) {
                            ChunkyButton(title: "New game", fill: .pink, enabled: !isBusy) { startOver() }
                            ChunkyButton(title: "Give up", fill: .paper, enabled: isPlaying) { giveUp() }
                        }
                        .style(.margin(t: 24))
                    }
                    .style(
                        .padding(20),
                        .background(.paper),
                        .borderWidth(4),
                        .borderStyle("solid"),
                        .borderColor(.ink),
                        .boxShadow(.hard(10))
                    )

                    FooterView()
                }
            }
            .style(.width(.percent(100)), .margin(x: .auto))
        }
        .style(
            .position(.fixed),
            .inset(0),
            .overflow(.auto),
            .padding(t: 56, r: 16, b: 48, l: 16),
            .background(.graphPaper),
            .color(.ink),
            .fontFamily(.body)
        )
        .task { await newGame() }
    }

    private var isPlaying: Bool {
        !isBusy && game != nil && !dug.values.contains(0) && revealed == nil
    }

    private func startOver() {
        Task { await newGame() }
    }

    private func newGame() async {
        await perform {
            game = nil
            dug = [:]
            revealed = nil
            game = try await hunt.newGame(size: mapSize)
            note = "Dig anywhere."
        }
    }

    private func dig(_ cell: Cell) {
        guard let game else { return }
        Task {
            await perform {
                switch try await hunt.dig(cell, in: game) {
                case .found:
                    dug[cell] = 0
                    note = "Found it in \(dug.count) \(dug.count == 1 ? "dig" : "digs")."
                case .away(let steps):
                    dug[cell] = steps
                    note = "\(steps) \(steps == 1 ? "step" : "steps") away."
                }
            }
        }
    }

    private func giveUp() {
        guard let game else { return }
        Task {
            await perform {
                revealed = try await hunt.reveal(game)
                note = "It was here."
            }
        }
    }

    private func perform(_ call: () async throws -> Void) async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await call()
        } catch {
            note = "\(error)"
        }
    }
}

@View
private struct IntroView {
    var body: some View {
        FlexColumn(align: .start) {
            a(.href("https://github.com/elementary-swift/covalent-rpc")) { "★ covalent-rpc · proof of concept ↗" }
                .style(
                    .display(.init(rawValue: "inline-block")),
                    .padding(y: 6, x: 12),
                    .background(.ink),
                    .color(.lime),
                    .fontFamily(.mono),
                    .fontSize(.rem(0.8)),
                    .fontWeight(.bold),
                    .letterSpacing(.em(0.04)),
                    .textDecoration("none"),
                    .cursor(.pointer),
                    .transform(.rotate(-2)),
                    .boxShadow(.hard(4, .pink)),
                    .quickTransition
                )
                .style(when: .hover, .transform(.rotate(0)), .boxShadow(.hard(6, .pink)))
            Heading("Treasure hunt")
                .style(
                    .margin(t: 20, b: 14),
                    .fontFamily(.display),
                    .fontSize("clamp(2.6rem, 11vw, 4.75rem)"),
                    .fontWeight(.normal),
                    .lineHeight("0.9"),
                    .letterSpacing(.em(-0.02)),
                    .textTransform("uppercase"),
                    .textShadow("4px 4px 0 \(CSSColor.pink.rawValue)")
                )
            Paragraph("One treasure per game. Only the server knows where. Dig, read the distance, close in.")
                .style(.margin(0), .maxWidth(560), .fontSize(.rem(1.15)), .fontWeight(.medium), .lineHeight("1.4"))
            Paragraph {
                "This page is Embedded Swift compiled to WebAssembly. Its backend API is a plain Swift "
                Code(text: "distributed protocol")
                " and "
                Link(title: "covalent-rpc", href: "https://github.com/elementary-swift/covalent-rpc")
                " turns "
                Code(text: "try await hunt.dig(cell, in: game)")
                " into a JSON call to a Swift actor on AWS Lambda."
            }
            .style(
                .margin(t: 20),
                .padding(y: 14, x: 16),
                .background(.lime),
                .borderWidth(3),
                .borderStyle("solid"),
                .borderColor(.ink),
                .boxShadow(.hard(5)),
                .fontSize(.rem(0.92)),
                .lineHeight("1.5")
            )
        }
    }
}

/// The squares, with what each dig turned up.
@View
private struct MapView {
    var size: Int
    /// Steps to the treasure from each cell dug so far.
    var dug: [Cell: Int]
    var revealed: Cell?
    var canDig: Bool
    var onDig: (Cell) -> Void

    var body: some View {
        FlexColumn(gap: 3) {
            for row in 0..<size {
                FlexRow(gap: 3) {
                    for column in 0..<size {
                        let cell = Cell(row: row, column: column)
                        if let reaction = reaction(at: cell) {
                            TreasureSquare(reaction: reaction)
                        } else {
                            Square(steps: dug[cell], enabled: canDig && dug[cell] == nil) { onDig(cell) }
                        }
                    }
                }
            }
        }
    }

    private func reaction(at cell: Cell) -> Reaction? {
        if dug[cell] == 0 { return .found }
        if revealed == cell { return .gaveUp }
        return nil
    }
}

@View
private struct Square {
    /// Steps to the treasure, once dug.
    var steps: Int?
    var isTreasure = false
    var enabled: Bool
    var onDig: () -> Void

    var body: some View {
        button(.type(.button)) { isTreasure ? "★" : steps.map { String($0) } ?? "" }
            .attributes(.disabled, when: !enabled)
            .onClick { onDig() }
            .style(
                .width(.square),
                .height(.square),
                .padding(t: 0, b: isTreasure ? 1 : 0),
                .borderWidth(2),
                .borderStyle("solid"),
                .borderColor(.ink),
                .borderRadius(0),
                .background(fill),
                .color(.ink),
                .fontFamily(isTreasure ? .symbol : .mono),
                .fontSize(isTreasure ? .rem(1.3) : .rem(1.05)),
                .fontWeight(.extraBold),
                .lineHeight(isTreasure ? "1" : "normal"),
                .textAlign(.center),
                .cursor(.pointer),
                .boxShadow(.hard(2)),
                .quickTransition
            )
            .style(when: .hover, .transform(.translate(-2, -2)), .boxShadow(.hard(4)), .background(.lime))
            .style(when: .active, .transform(.translate(2, 2)), .boxShadow(.hard(0)), .pressTransition)
            // Dug squares and the board between turns: undo the hover lift and the lime, which sticks after a tap on touch screens.
            .style(
                when: .disabled,
                .transform("none"),
                .boxShadow(.hard(2)),
                .background(fill),
                .cursor(.default),
                .disableTransition
            )
    }

    private var fill: CSSColor {
        if isTreasure { return .gold }
        guard let steps else { return .paper }
        // Red when close, blue when far.
        return "hsl(\(min(steps - 1, 17) * 13) 80% 64%)"
    }
}

/// The treasure's square, which reacts once when it shows up.
///
/// Its own view so only this square carries the animated transform, which would
/// otherwise override the hover and press styles of every other square.
@View
private struct TreasureSquare {
    var reaction: Reaction
    @State var hasAppeared = false

    var body: some View {
        Square(isTreasure: true, enabled: false) {}
            .phaseAnimator(reaction.poses, trigger: hasAppeared) { square, pose in
                square
                    .offset(y: pose.lift)
                    .rotationEffect(.degrees(pose.tilt))
                    .scaleEffect(x: pose.scaleX, y: pose.scaleY)
            } animation: {
                reaction.animation(into: $0)
            }
            .onAppear { hasAppeared = true }
    }
}

private enum Reaction {
    /// Squash, jump out at the player, flip like a coin, land.
    case found
    /// Sink a little, sway, sigh back into place.
    case gaveUp

    var poses: [Pose] {
        switch self {
        case .found: [.rest, .crouch, .hop, .flip, .flipBack]
        case .gaveUp: [.rest, .droop, .swayLeft, .swayRight]
        }
    }

    func animation(into pose: Pose) -> Animation {
        switch (self, pose) {
        case (.found, .rest): .bouncy(duration: 0.6, extraBounce: 0.25)
        case (.gaveUp, .rest): .smooth(duration: 0.55)
        case (_, .crouch): .easeOut(duration: 0.12)
        case (_, .hop): .bouncy(duration: 0.45, extraBounce: 0.2)
        case (_, .flip), (_, .flipBack): .easeInOut(duration: 0.2)
        case (_, .droop): .easeInOut(duration: 0.3)
        case (_, .swayLeft), (_, .swayRight): .easeInOut(duration: 0.38)
        }
    }
}

private enum Pose {
    case rest
    case crouch, hop, flip, flipBack
    case droop, swayLeft, swayRight

    /// Points, applied inside the scale, so the rise grows with the tile.
    var lift: Double {
        switch self {
        case .rest: 0
        case .crouch: 2
        case .droop, .swayLeft, .swayRight: 3
        default: -8
        }
    }

    var tilt: Double {
        switch self {
        case .swayLeft: -7
        case .swayRight: 4
        default: 0
        }
    }

    var scaleX: Double {
        switch self {
        case .rest: 1
        case .crouch: 1.15
        case .flip: -1.7
        case .droop, .swayLeft, .swayRight: 0.97
        default: 1.7
        }
    }

    var scaleY: Double {
        switch self {
        case .rest: 1
        case .crouch: 0.8
        case .droop, .swayLeft, .swayRight: 0.95
        default: 1.7
        }
    }
}

@View
private struct FooterView {
    var body: some View {
        Paragraph {
            "UI in "
            Link(title: "ElementaryUI", href: "https://elementary.codes")
            " compiled to Embedded Swift WebAssembly, calling over "
            Link(title: "covalent-rpc", href: "https://github.com/elementary-swift/covalent-rpc")
            " into a Swift distributed actor on "
            Link(title: "AWS Lambda", href: "https://github.com/awslabs/swift-aws-lambda-runtime")
            ". "
            Link(
                title: "Source of this game ↗",
                href: "https://github.com/elementary-swift/covalent-rpc/tree/main/Examples/TreasureHunt"
            )
        }
        .style(.margin(0), .fontFamily(.mono), .fontSize(.rem(0.78)), .lineHeight("1.6"))
    }
}

@View
private struct Link {
    var title: String
    var href: String

    var body: some View {
        a(.href(href)) { title }
            .style(
                .color(.ink),
                .fontWeight(.bold),
                .textDecoration("underline 3px \(CSSColor.pink.rawValue)"),
                .whiteSpace("nowrap"),
                .cursor(.pointer)
            )
    }
}

@View
private struct Code {
    var text: String

    var body: some View {
        code { text }
            .style(
                .padding(y: 1, x: 5),
                .background(.paper),
                .borderWidth(2),
                .borderStyle("solid"),
                .borderColor(.ink),
                .fontFamily(.mono),
                .fontSize(.em(0.88)),
                .whiteSpace("nowrap")
            )
    }
}

@View
private struct Chip {
    var text: String
    var fill: CSSColor

    var body: some View {
        Paragraph(text)
            .style(
                .margin(0),
                .padding(y: 4, x: 10),
                .background(fill),
                .borderWidth(2),
                .borderStyle("solid"),
                .borderColor(.ink),
                .fontFamily(.mono),
                .fontSize(.rem(0.75)),
                .fontWeight(.bold),
                .letterSpacing(.em(0.04)),
                .textTransform("uppercase"),
                .whiteSpace("nowrap")
            )
    }
}

@View
private struct ChunkyButton {
    var title: String
    var fill: CSSColor
    var enabled: Bool
    var action: () -> Void

    var body: some View {
        button(.type(.button)) { title }
            .attributes(.disabled, when: !enabled)
            .onClick { action() }
            .style(
                .padding(y: 12, x: 20),
                .minHeight(48),
                .borderWidth(3),
                .borderStyle("solid"),
                .borderColor(.ink),
                .borderRadius(0),
                .background(fill),
                .color(.ink),
                .fontFamily(.display),
                .fontSize(.rem(0.95)),
                .fontWeight(.normal),
                .letterSpacing(.em(0.03)),
                .textTransform("uppercase"),
                .cursor(.pointer),
                .boxShadow(.hard(5)),
                .releaseTransition
            )
            .style(when: .hover, .transform(.translate(-1, -1)), .boxShadow(.hard(6)))
            .style(when: .active, .transform(.translate(3, 3)), .boxShadow(.hard(2)), .pressTransition)
            .style(when: .disabled, .transform("none"), .boxShadow(.hard(5)), .opacity(0.35), .cursor(.default), .disableTransition)
    }
}

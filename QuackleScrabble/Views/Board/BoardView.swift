import SwiftUI

/// Where the board's squares are on screen. BoardView draws with it, and the same numbers are
/// used to place a dropped tile and the opponent's flying tiles, so that the three agree.
/// All points are in the "game" coordinate space of GameView.
struct BoardLayout: Equatable {
    static let labelWidth: CGFloat = 16  // the row numbers
    static let gap: CGFloat = 0.5        // left of every column; rows have no gap between them
    static let zoomedIn: CGFloat = 2.5

    /// The area that the board is drawn in. Zooming does not change it: the board is enlarged
    /// inside it, and cut off at its edges.
    private(set) var frame: CGRect
    private(set) var rows: Int
    private(set) var cols: Int

    // A zoomed board is enlarged around `zoomAnchor` and then moved by `pan`, which is always
    // kept small enough for the board to fill the frame.
    private(set) var zoom: CGFloat = 1
    private(set) var zoomAnchor: UnitPoint = .center
    private(set) var pan: CGSize = .zero

    init(frame: CGRect = .zero, rows: Int = 15, cols: Int = 15) {
        self.frame = frame
        self.rows = rows
        self.cols = cols
    }

    var isZoomed: Bool { zoom > 1 }

    /// The same view of the board in another place or size, e.g. after the window was resized.
    func moved(to frame: CGRect, rows: Int, cols: Int) -> BoardLayout {
        var layout = self
        layout.frame = frame
        layout.rows = rows
        layout.cols = cols
        return layout.panned(by: .zero)
    }

    /// Enlarged around a point, which is given as a fraction of the frame.
    func zoomedIn(at anchor: UnitPoint) -> BoardLayout {
        var layout = zoomedOut()
        layout.zoom = Self.zoomedIn
        layout.zoomAnchor = anchor
        return layout.panned(by: .zero)
    }

    func zoomedOut() -> BoardLayout {
        BoardLayout(frame: frame, rows: rows, cols: cols)
    }

    /// Moved as far as is possible without uncovering the area beside the board.
    func panned(by distance: CGSize) -> BoardLayout {
        // The pan with which the left and top edges of the board are on those of the frame ...
        let left = (zoom - 1) * zoomAnchor.x * frame.width
        let top = (zoom - 1) * zoomAnchor.y * frame.height
        // ... and the right and bottom ones.
        let right = min(left, left + frame.width - zoom * frame.width)
        let bottom = min(top, top + frame.height - zoom * boardHeight)
        var layout = self
        layout.pan.width = min(max(pan.width + distance.width, right), left)
        layout.pan.height = min(max(pan.height + distance.height, bottom), top)
        return layout
    }

    /// Side of a square on the board when it is not zoomed.
    var squareSize: CGFloat {
        max(0, (frame.width - Self.labelWidth) / CGFloat(cols) - Self.gap)
    }

    /// Height of the row of column letters.
    var headerHeight: CGFloat { squareSize / 2 }

    /// Height of the board when it is not zoomed.
    private var boardHeight: CGFloat { headerHeight + squareSize * CGFloat(rows) }

    /// The point of the unzoomed board that zooming leaves in place.
    private var fixedPoint: CGPoint {
        CGPoint(x: frame.minX + zoomAnchor.x * frame.width, y: frame.minY + zoomAnchor.y * frame.height)
    }

    /// The square at a point on the screen, or nil if there is none.
    func square(at point: CGPoint) -> (row: Int, col: Int)? {
        // A zoomed board goes on beyond its frame, but out there it cannot be seen: what the
        // player is pointing at is something else, such as the rack.
        guard frame.contains(point), squareSize > 0 else { return nil }
        let x = (point.x - pan.width - fixedPoint.x) / zoom + fixedPoint.x
        let y = (point.y - pan.height - fixedPoint.y) / zoom + fixedPoint.y
        let fromLeft = x - (frame.minX + Self.labelWidth + Self.gap)
        let fromTop = y - (frame.minY + headerHeight)
        guard fromLeft >= 0, fromTop >= 0 else { return nil }
        let col = Int(fromLeft / (squareSize + Self.gap))
        let row = Int(fromTop / squareSize)
        return row < rows && col < cols ? (row, col) : nil
    }

    /// The middle of a square, where it is on the screen.
    func center(row: Int, col: Int) -> CGPoint {
        let x = frame.minX + Self.labelWidth + Self.gap + (squareSize + Self.gap) * CGFloat(col) + squareSize / 2
        let y = frame.minY + headerHeight + squareSize * CGFloat(row) + squareSize / 2
        return CGPoint(
            x: (x - fixedPoint.x) * zoom + fixedPoint.x + pan.width,
            y: (y - fixedPoint.y) * zoom + fixedPoint.y + pan.height
        )
    }
}

struct BoardView: View {
    @Environment(QuackleEngine.self) var engine

    @GestureState private var panInProgress: CGSize = .zero
    @GestureState private var isDraggingTile = false

    var body: some View {
        let board = engine.board
        if board.isEmpty {
            Text("No board")
        } else {
            let cols = board[0].count
            let rows = board.count
            let fixedWidth = BoardLayout.labelWidth + BoardLayout.gap * CGFloat(cols)

            GeometryReader { geo in
                let frame = geo.frame(in: .named("game"))
                let layout = BoardLayout(frame: frame, rows: rows, cols: cols)
                let squareSize = layout.squareSize
                let shown = engine.boardLayout.panned(by: panInProgress)

                VStack(spacing: 0) {
                    // Column headers
                    HStack(spacing: BoardLayout.gap) {
                        Color.clear
                            .frame(width: BoardLayout.labelWidth, height: layout.headerHeight)
                        ForEach(0..<cols, id: \.self) { col in
                            Text(String(UnicodeScalar(65 + col)!))
                                .font(.system(size: max(7, squareSize * 0.35), weight: .bold))
                                .frame(width: squareSize, height: layout.headerHeight)
                        }
                    }
                    .accessibilityHidden(true)

                    ForEach(0..<rows, id: \.self) { row in
                        HStack(spacing: BoardLayout.gap) {
                            Text("\(row + 1)")
                                .font(.system(size: max(7, squareSize * 0.3), weight: .bold))
                                .frame(width: BoardLayout.labelWidth, height: squareSize)
                                .accessibilityHidden(true)

                            ForEach(0..<cols, id: \.self) { col in
                                squareView(board[row][col], row: row, col: col, size: squareSize)
                            }
                        }
                    }
                }
                // The zoom is anchored at a fraction of the whole area, so fill all of it.
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .scaleEffect(shown.zoom, anchor: shown.zoomAnchor)
                .offset(shown.pan)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture()
                        .updating($panInProgress) { value, pan, _ in pan = value.translation }
                        .onEnded { engine.boardLayout = engine.boardLayout.panned(by: $0.translation) }
                )
                .onTapGesture(count: 2) { location in
                    withAnimation(.easeInOut(duration: 0.3)) {
                        if engine.boardLayout.isZoomed {
                            engine.boardLayout = engine.boardLayout.zoomedOut()
                        } else {
                            // Zoom into the tapped point
                            let point = UnitPoint(x: location.x / geo.size.width, y: location.y / geo.size.height)
                            engine.boardLayout = engine.boardLayout.zoomedIn(at: point)
                        }
                    }
                }
                .onChange(of: frame, initial: true) {
                    engine.boardLayout = engine.boardLayout.moved(to: frame, rows: rows, cols: cols)
                }
            }
            // As large as fits. The row numbers and the gaps have a fixed width, so they are kept
            // out of the ratio.
            .padding(.leading, -fixedWidth)
            .aspectRatio(CGFloat(cols) / (CGFloat(rows) + 0.5), contentMode: .fit)
            .padding(.leading, fixedWidth)
            .clipped()
            .onChange(of: isDraggingTile) { _, dragging in
                // Later, so that a drag that ended normally has been dealt with by endDrag().
                if !dragging { Task { engine.cancelDrag() } }
            }
        }
    }

    @ViewBuilder
    private func squareView(_ square: SquareModel, row: Int, col: Int, size: CGFloat) -> some View {
        let tentative = engine.tentativeLetterAt(row: row, col: col)
        // While a tile is flying to this square, leave the square empty.
        let isAnimatingTarget = engine.isAnimatingAIMove && engine.aiAnimTiles.contains {
            $0.targetRow == row && $0.targetCol == col
        }
        let view = SquareView(
            square: isAnimatingTarget ? SquareModel(letter: nil, isBlank: false, bonus: square.bonus) : square,
            tentative: tentative,
            isValid: engine.isTentativeMoveValid,
            hasTentativeTiles: !engine.tentativePlacements.isEmpty,
            row: row,
            col: col,
            size: size
        )
        .accessibilityAction { engine.activateSquare(row: row, col: col) }

        if tentative != nil {
            let source = DragSource.board(row: row, col: col)
            view.gesture(
                DragGesture(minimumDistance: 5, coordinateSpace: .named("game"))
                    .updating($isDraggingTile) { _, dragging, _ in dragging = true }
                    .onChanged { value in
                        if engine.activeDragSource == nil {
                            engine.startDragFromBoard(row: row, col: col)
                        }
                        if engine.activeDragSource == source {
                            engine.updateDragLocation(value.location)
                        }
                    }
                    .onEnded { _ in
                        if engine.activeDragSource == source { engine.endDrag() }
                    }
            )
        } else {
            view
        }
    }
}

struct SquareView: View {
    let square: SquareModel
    let tentative: TilePlacement?
    let isValid: Bool
    let hasTentativeTiles: Bool
    let row: Int
    let col: Int
    let size: CGFloat

    var body: some View {
        ZStack {
            Rectangle()
                .fill(backgroundColor)
                .frame(width: size, height: size)

            if let t = tentative {
                Text(t.isBlank ? t.letter.lowercased() : t.letter)
                    .font(.system(size: size * 0.5, weight: .bold))
                    .foregroundColor(.white)
                if !t.isBlank {
                    Text("\(TileModel.tilePoints[t.letter.uppercased()] ?? 0)")
                        .font(.system(size: size * 0.2, weight: .bold))
                        .foregroundColor(.white.opacity(0.85))
                        .padding(size * 0.04)
                        .frame(width: size, height: size, alignment: .bottomTrailing)
                }
            } else if let letter = square.letter {
                Text(square.isBlank ? letter.lowercased() : letter)
                    .font(.system(size: size * 0.5, weight: .bold))
                    .foregroundColor(square.isBlank ? .red : .black)
                if !square.isBlank {
                    Text("\(TileModel.tilePoints[letter.uppercased()] ?? 0)")
                        .font(.system(size: size * 0.2, weight: .bold))
                        .foregroundColor(.black.opacity(0.5))
                        .padding(size * 0.04)
                        .frame(width: size, height: size, alignment: .bottomTrailing)
                }
            } else {
                Text(bonusText)
                    .font(.system(size: size * 0.22, weight: .bold))
                    .foregroundColor(.white.opacity(0.8))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenText)
    }

    /// What VoiceOver says, e.g. "8 H, double word" or "8 H, A, 1 point".
    private var spokenText: String {
        var parts = ["\(row + 1) \(UnicodeScalar(65 + col).map(String.init) ?? "")"]
        func add(letter: String, isBlank: Bool) {
            let points = isBlank ? 0 : TileModel.tilePoints[letter.uppercased()] ?? 0
            parts += [letter.uppercased(), isBlank ? "blank" : points == 1 ? "1 point" : "\(points) points"]
        }
        if let tentative {
            add(letter: tentative.letter, isBlank: tentative.isBlank)
            parts.append("not submitted yet")
        } else if let letter = square.letter {
            add(letter: letter, isBlank: square.isBlank)
        } else {
            switch square.bonus {
            case .tripleWord: parts.append("triple word")
            case .doubleWord: parts.append("double word")
            case .tripleLetter: parts.append("triple letter")
            case .doubleLetter: parts.append("double letter")
            case .none: parts.append("empty")
            }
        }
        return parts.joined(separator: ", ")
    }

    var bonusText: String {
        switch square.bonus {
        case .tripleWord: return "TW"
        case .doubleWord: return "DW"
        case .tripleLetter: return "TL"
        case .doubleLetter: return "DL"
        case .none:
            if row == 7 && col == 7 { return "\u{2605}" }
            return ""
        }
    }

    var backgroundColor: Color {
        if tentative != nil {
            // Red if invalid, green if valid
            if hasTentativeTiles && isValid {
                return Color(red: 0.2, green: 0.7, blue: 0.2) // green
            } else {
                return Color(red: 0.85, green: 0.25, blue: 0.25) // red
            }
        }
        if square.letter != nil {
            return Color(red: 1.0, green: 0.92, blue: 0.80)
        }
        switch square.bonus {
        case .tripleWord: return Color(red: 0.94, green: 0.31, blue: 0.37)
        case .doubleWord: return Color(red: 1.0, green: 0.58, blue: 0.77)
        case .tripleLetter: return Color(red: 0.11, green: 0.41, blue: 0.94)
        case .doubleLetter: return Color(red: 0.13, green: 0.74, blue: 0.94)
        case .none:
            if row == 7 && col == 7 {
                return Color(red: 1.0, green: 0.58, blue: 0.77)
            }
            return Color(red: 0.95, green: 0.93, blue: 0.88)
        }
    }
}

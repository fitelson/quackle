import Foundation
import Observation
import SwiftUI

// The bridge has no locks of its own. QuackleEngine sees to it that the main thread and
// bridgeQueue do not use it at the same time (see withBridgeSync).
extension QuackleBridge: @unchecked Sendable {}

enum ActiveSheet: Identifiable {
    case blankPicker, topMoves, history, skillSlider, pastGames
    var id: Self { self }
}

enum BonusType {
    case none, doubleLetter, tripleLetter, doubleWord, tripleWord
}

enum GameMode {
    case ai
    case multiplayer
}

/// Which game the bridge is holding. Not always the same as `GameMode`: after a forfeit the
/// start screen is up and the mode is `.ai`, but the online game is still in the bridge.
enum LoadedGame {
    case none, ai, online
}

struct TileModel: Identifiable, Equatable {
    let id = UUID()
    let letter: String
    let points: Int
    let isBlank: Bool

    static func == (lhs: TileModel, rhs: TileModel) -> Bool {
        lhs.id == rhs.id
    }

    static let tilePoints: [String: Int] = [
        "A": 1, "B": 3, "C": 3, "D": 2, "E": 1, "F": 4, "G": 2, "H": 4,
        "I": 1, "J": 8, "K": 5, "L": 1, "M": 3, "N": 1, "O": 1, "P": 3,
        "Q": 10, "R": 1, "S": 1, "T": 1, "U": 1, "V": 4, "W": 4, "X": 8,
        "Y": 4, "Z": 10, "?": 0
    ]
}

struct SquareModel {
    let letter: String?
    let isBlank: Bool
    let bonus: BonusType
}

struct MoveModel: Identifiable {
    let id = UUID()
    let description: String
    let score: Int
    let equity: Double
}

struct PlayerModel {
    let name: String
    let score: Int
}

/// Something that the player is told in an alert.
struct AlertMessage: Equatable {
    let title: String
    let text: String
}

enum DragSource: Equatable {
    case rack(tileId: UUID)
    case board(row: Int, col: Int)
}

@MainActor
@Observable
class QuackleEngine {
    var board: [[SquareModel]] = []
    var rack: [TileModel] = []
    var players: [PlayerModel] = []
    var currentPlayerName: String = ""
    var isHumanTurn: Bool = true
    var isGameOver: Bool = false
    var tilesInBag: Int = 100
    var opponentTileCount: Int = 7
    var turnNumber: Int = 0
    var isInitialized: Bool = false
    var loadingProgress: Double = 0.0
    var loadingStatus: String = ""
    /// Why the app cannot start. The loading screen goes on showing it.
    private(set) var loadingError: String? = nil

    /// The message that is on screen (ContentView shows it). Later ones wait until it is closed.
    private(set) var message: AlertMessage? = nil
    private var waitingMessages: [AlertMessage] = []
    private var isAlertClosing = false

    // Tile placement state
    var tentativePlacements: [TilePlacement] = []
    var availableRack: [TileModel] = []  // rack minus placed tiles
    var isTentativeMoveValid: Bool = false  // real-time validation
    var tentativeMoveScore: Int = 0  // score preview for valid tentative move
    var tentativeMoveString: String? = nil  // the built move string
    var activeSheet: ActiveSheet? = nil  // single sheet presentation
    var pendingBlankRow: Int = -1
    var pendingBlankCol: Int = -1

    // Drag and drop state
    var activeDragSource: DragSource? = nil
    var activeDragLetter: String = ""
    var activeDragIsBlank: Bool = false
    var activeDragPoints: Int = 0
    var activeDragLocation: CGPoint = .zero
    var boardLayout = BoardLayout()  // where the squares are on screen, zoom and pan included
    var rackFrame: CGRect = .zero
    /// VoiceOver only: the rack tile that will go on the next square chosen.
    var pickedUpTileID: UUID? = nil
    var rackReorderIndex: Int? = nil  // live preview index during rack drag
    var isExchangeMode: Bool = false  // exchange tile selection mode
    var exchangeSelectedIds: Set<UUID> = []  // rack tiles selected for exchange
    /// How strong the AI will be in the next new game: 0 = low, 0.5 = medium, 1 = high.
    var skillLevel: Double = 0.5 {
        didSet { defaults.set(skillLevel, forKey: Self.skillLevelKey) }
    }
    /// How strong the AI is in the AI game that is loaded: the `skillLevel` it was started with.
    private(set) var gameSkillLevel: Double = 0.5
    /// Fraction (0–1) of bingo words the AI "knows". Set independently of skillLevel, with its
    /// own slider: skillLevel controls move quality (meanLoss/stdDev), this controls bingo
    /// vocabulary, and it is passed to the bridge anew for every AI turn.
    var bingoKnowledge: Double = 0.10 {
        didSet { defaults.set(bingoKnowledge, forKey: Self.bingoKnowledgeKey) }
    }
    var moveHistory: [MoveHistoryEntry] = []
    var topMoves: [MoveModel] = []
    var humanFirst: Bool = true
    var showModeSelection: Bool = false

    var gameMode: GameMode = .ai
    private(set) var loadedGame: LoadedGame = .none

    // Multiplayer state
    var localPlayerIndex: Int = 0
    var multiplayerPlayer1ID: String = ""
    var multiplayerPlayer2ID: String = ""
    var multiplayerMatchID: String = ""
    var onMultiplayerMoveCommitted: (() -> Void)?
    /// Who won, once the game is over (nil otherwise).
    var gameResultMessage: String?

    /// Finished-game archive (set by the app). Recorded once per game when it ends.
    var historyStore: GameHistoryStore?
    /// Guards archiveIfOver() so a game is archived exactly once — set true when
    /// a game ends (or when an already-over game is loaded, so reloads don't re-record),
    /// reset false when a fresh game starts.
    private var hasRecordedGameOver = false

    var isLocalPlayerTurn: Bool = true

    // AI move animation state
    var isAnimatingAIMove: Bool = false
    var aiAnimPhase: Int = 0  // 0=face-down at rack, 1=face-up at rack, 2=face-up flying to board
    var aiAnimTiles: [AIAnimTile] = []
    var opponentRackOrigin: CGPoint = .zero  // middle of opponent rack in "game" space
    /// Off in the unit tests, which play whole games.
    var animatesMoves = true
    private var animationTask: Task<Void, Never>?
    /// Tracks the in-flight AI compute/trigger so a game (re)start can invalidate it.
    private var aiTriggerTask: Task<Void, Never>?
    /// True only while `haveComputerPlay` is ACTUALLY executing on the bridge queue
    /// (set/cleared around the queue dispatch, NOT reset by cancelAIWork). withBridgeSync
    /// uses this to decide whether it must serialize.
    private var bridgeQueueBusy = false
    /// Bumped on every game (re)start/restore so a stale AI result is discarded.
    private var aiGeneration = 0

    private let bridge: QuackleBridge = QuackleBridge.shared()
    private let bridgeQueue = DispatchQueue(label: "com.bef.quackle.bridge")
    private var hasStartedLoading = false

    /// Holds the saved AI game and the two AI settings. The tests pass one of their own.
    private let defaults: UserDefaults
    private static let savedGameKey = "savedGameState"
    private static let skillLevelKey = "aiSkillLevel"
    private static let bingoKnowledgeKey = "aiBingoKnowledge"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let stored = defaults.object(forKey: Self.skillLevelKey) as? Double { skillLevel = stored }
        if let stored = defaults.object(forKey: Self.bingoKnowledgeKey) as? Double { bingoKnowledge = stored }
    }

    /// Run a destructive bridge mutation (new game / restore — which `delete _game`).
    /// If a `haveComputerPlay` is actually on the queue, serialize behind it via
    /// `bridgeQueue.sync` so we can't free `_game` mid-compute (use-after-free).
    /// Otherwise run directly — the queue is idle, so there's nothing to race, and we
    /// avoid `DispatchQueue.sync` from a Swift-concurrency context (unsafeForcedSync).
    /// Callers always `cancelAIWork()` first, which bumps the generation so a not-yet-
    /// dispatched compute bails instead of running against the new `_game`.
    private func withBridgeSync(_ body: @escaping () -> Void) {
        if bridgeQueueBusy {
            bridgeQueue.sync(execute: body)
        } else {
            body()
        }
    }

    /// Clear what the player was in the middle of: a drag, an exchange, choosing a letter for a
    /// blank. Called when the player's turn ends, when an exchange begins, and when a game is
    /// (re)loaded, such as when an opponent's move arrives. A tile still under the finger would
    /// otherwise land on a board that has changed, and an exchange would stay open into the next
    /// turn.
    private func resetTransientInteractionState() {
        cancelExchange()
        cancelDrag()
        pickedUpTileID = nil
        if activeSheet == .blankPicker { activeSheet = nil }
        pendingBlankRow = -1
        pendingBlankCol = -1
    }

    /// Invalidate any in-flight/pending AI work; call at every game (re)start/restore.
    private func cancelAIWork() {
        aiGeneration &+= 1
        aiTriggerTask?.cancel()
        aiTriggerTask = nil
        animationTask?.cancel()
        animationTask = nil
        // Cancelling animationTask orphans its cleanup, so reset the animation DISPLAY
        // state here. Otherwise isAnimatingAIMove stays true with stale aiAnimTiles, and
        // BoardView keeps hiding those squares (isAnimatingTarget) — tiles "disappear"
        // when you switch games mid-AI-animation and come back.
        isAnimatingAIMove = false
        aiAnimTiles = []
        aiAnimPhase = 0
    }

    private var canCommitCurrentTurn: Bool {
        guard !isGameOver else { return false }
        switch gameMode {
        case .ai: return loadedGame == .ai && isHumanTurn
        case .multiplayer: return loadedGame == .online && isLocalPlayerTurn
        }
    }

    /// True while an online game has been opened whose first position has not arrived.
    var isWaitingForOnlineGame: Bool { gameMode == .multiplayer && loadedGame == .none }

    /// Whether tiles may be moved about: on your own turn, and in an online game also during
    /// the opponent's turn, to try out moves. Never on a finished board.
    private var canPlaceTiles: Bool {
        !isGameOver && !isAnimatingAIMove && (gameMode == .multiplayer || isLocalPlayerTurn)
    }

    /// The local player's index in `players`: 0 for whoever moves first.
    var localIndex: Int {
        gameMode == .multiplayer ? localPlayerIndex : (humanFirst ? 0 : 1)
    }

    /// Load the dictionary and the saved game. Does nothing the second time: on the Mac, every
    /// window that opens calls this.
    func initialize() {
        guard !hasStartedLoading else { return }
        guard let dataPath = Bundle.main.path(forResource: "data", ofType: nil) else {
            loadingError = "Could not find data directory in bundle"
            return
        }
        hasStartedLoading = true
        loadingError = nil

        // Clear saved AI game if app version changed (avoids stale state)
        let currentBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let savedBuild = defaults.string(forKey: "lastAppBuild") ?? ""
        if currentBuild != savedBuild {
            defaults.removeObject(forKey: Self.savedGameKey)
            defaults.set(currentBuild, forKey: "lastAppBuild")
        }

        loadingStatus = "Setting up engine..."
        loadingProgress = 0.0

        let bridge = self.bridge
        let lexicon = "csw19"
        let queue = self.bridgeQueue

        Task {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                queue.async { bridge.initStage1Setup(withDataPath: dataPath); c.resume() }
            }
            self.loadingProgress = 0.25
            self.loadingStatus = "Loading dictionary..."

            let dawgOK = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                queue.async { c.resume(returning: bridge.initStage2LoadDawg(lexicon)) }
            }
            guard dawgOK else {
                self.loadingError = "Failed to load dictionary"
                self.hasStartedLoading = false
                return
            }
            self.loadingProgress = 0.50
            self.loadingStatus = "Loading word graph..."

            let gaddagOK = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                queue.async { c.resume(returning: bridge.initStage3LoadGaddag(lexicon)) }
            }
            if !gaddagOK {
                print("[QuackleEngine] Warning: GADDAG not loaded — move generation will be slower")
            }
            self.loadingProgress = 0.75
            self.loadingStatus = "Loading strategy..."

            let strategyOK = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                queue.async { c.resume(returning: bridge.initStage4LoadStrategy(lexicon)) }
            }
            if !strategyOK {
                print("[QuackleEngine] Warning: strategy tables missing — the AI will judge moves less well")
            }
            self.loadingProgress = 0.90
            self.loadingStatus = "Starting game..."

            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                queue.async { bridge.initStageFinalize(); c.resume() }
            }
            self.loadingProgress = 1.0
            self.isInitialized = true
            if !self.loadSavedGame() { self.showModeSelection = true }
        }
    }

    /// Start a new AI game. This replaces the saved one: the start screen asks first.
    func startNewGame() {
        defaults.removeObject(forKey: Self.savedGameKey)
        // Invalidate any in-flight AI work and serialize the destructive bridge
        // mutation behind it (it deletes _game) so it can't run while a previous
        // haveComputerPlay is still using the old _game on the bridge queue.
        prepareForGame(sameAsBefore: false)
        gameSkillLevel = skillLevel
        let meanLoss = skillMeanLoss, stdDev = skillStdDev
        withBridgeSync { self.bridge.startNewGame(withHumanName: "You", aiMeanLoss: meanLoss, aiStdDev: stdDev) }
        guard bridge.numberOfPlayers() == 2 else {
            showBridgeFailure("Could not start a new game.")
            return
        }
        loadedGame = .ai
        gameMode = .ai
        showModeSelection = false
        moveHistory = []
        hasRecordedGameOver = false  // fresh game → its eventual game-over will be archived
        // NOTE: Do NOT clear onMultiplayerMoveCommitted here — it must survive
        // across game mode switches so multiplayer moves always get submitted.
        refreshState()
        triggerAISoon()
    }

    /// Clear the previous game off the screen before another one is put in the bridge. Pass
    /// true if it is the same game again with a new move: the player's zoom and the order of
    /// the tiles on the rack are then kept.
    private func prepareForGame(sameAsBefore: Bool) {
        cancelAIWork()
        resetTransientInteractionState()
        clearTentativePlacements()
        gameResultMessage = nil
        if !sameAsBefore {
            rack = []
            availableRack = []
            boardLayout = boardLayout.zoomedOut()
        }
    }

    /// The bridge could not set up a game, and has thrown away the one it had.
    private func showBridgeFailure(_ message: String) {
        loadedGame = .none
        gameMode = .ai
        isGameOver = false
        showModeSelection = true
        showError(message)
    }

    /// If it is the AI's turn, let it move after a short pause.
    private func triggerAISoon() {
        guard !isHumanTurn, !isGameOver else { return }
        let gen = aiGeneration
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard gen == self.aiGeneration else { return }  // a newer game started
            self.triggerAIIfNeeded()
        }
    }

    // MARK: - Messages

    func showError(_ text: String) { show(AlertMessage(title: "Error", text: text)) }

    /// Tell the player news about an online game.
    func showNotice(_ text: String) { show(AlertMessage(title: "Online Game", text: text)) }

    /// Messages are shown one after the other: one that arrives while another is on screen used
    /// to be lost.
    private func show(_ new: AlertMessage) {
        guard new != message, !waitingMessages.contains(new) else { return }
        waitingMessages.append(new)
        showNextMessage()
    }

    private func showNextMessage() {
        guard message == nil, !isAlertClosing, !waitingMessages.isEmpty else { return }
        message = waitingMessages.removeFirst()
    }

    /// The player has closed the alert.
    func messageWasRead() {
        guard message != nil else { return }
        message = nil
        // SwiftUI does not show an alert that comes while the last one is still closing.
        isAlertClosing = true
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            isAlertClosing = false
            showNextMessage()
        }
    }

    // MARK: - Drag and Drop

    func startDragFromRack(tile: TileModel) {
        guard canPlaceTiles else { return }
        activeDragSource = .rack(tileId: tile.id)
        activeDragLetter = tile.isBlank ? "?" : tile.letter
        activeDragIsBlank = tile.isBlank
        activeDragPoints = tile.points
        if let idx = availableRack.firstIndex(where: { $0.id == tile.id }) {
            rackReorderIndex = idx
        }
    }

    func startDragFromBoard(row: Int, col: Int) {
        guard canPlaceTiles else { return }
        guard let placement = tentativeLetterAt(row: row, col: col) else { return }
        activeDragSource = .board(row: row, col: col)
        activeDragLetter = placement.isBlank ? placement.letter.lowercased() : placement.letter
        activeDragIsBlank = placement.isBlank
        activeDragPoints = placement.isBlank ? 0 : (TileModel.tilePoints[placement.letter.uppercased()] ?? 0)
    }

    /// Put a dragged tile back where it came from. SwiftUI does not report the end of a drag
    /// that the system cancels (when a call comes in, for example), so the views call this
    /// whenever a drag is no longer going on. After a normal end there is nothing left to do.
    func cancelDrag() {
        activeDragSource = nil
        rackReorderIndex = nil
    }

    func moveRackTile(tileId: UUID, toVisualIndex: Int) {
        var visual = availableRack
        guard let fromIdx = visual.firstIndex(where: { $0.id == tileId }) else { return }
        let toIdx = max(0, min(toVisualIndex, visual.count - 1))
        if fromIdx == toIdx { return }

        let tile = visual.remove(at: fromIdx)
        visual.insert(tile, at: toIdx)

        // Rebuild rack: available tiles get new order, unavailable tiles keep position
        let availableIds = Set(visual.map { $0.id })
        var newRack: [TileModel] = []
        var iter = visual.makeIterator()
        for oldTile in rack {
            if availableIds.contains(oldTile.id) {
                if let next = iter.next() {
                    newRack.append(next)
                }
            } else {
                newRack.append(oldTile)
            }
        }

        rack = newRack
        updateAvailableRack()
    }

    func updateDragLocation(_ location: CGPoint) {
        activeDragLocation = location
        if case .rack = activeDragSource {
            updateRackReorderIndex()
        }
    }

    private func updateRackReorderIndex() {
        let expandedFrame = rackFrame.insetBy(dx: -30, dy: -30)
        if expandedFrame.contains(activeDragLocation) {
            let tileSlot: CGFloat = 47
            let relX = activeDragLocation.x - rackFrame.minX
            let index = max(0, min(Int(relX / tileSlot), availableRack.count - 1))
            if index != rackReorderIndex {
                withAnimation(.easeInOut(duration: 0.15)) {
                    rackReorderIndex = index
                }
            }
        } else if rackReorderIndex != nil {
            withAnimation(.easeInOut(duration: 0.15)) {
                rackReorderIndex = nil
            }
        }
    }

    func endDrag() {
        guard let source = activeDragSource else { return }
        let finalReorderIndex = rackReorderIndex
        cancelDrag()
        // The turn may have ended, or the game, while the tile was in the air.
        guard canPlaceTiles else { return }

        let target = boardLayout.square(at: activeDragLocation)

        switch source {
        case .rack(let tileId):
            guard let tile = availableRack.first(where: { $0.id == tileId }) else { return }
            if let target, isFree(row: target.row, col: target.col) {
                place(tile, row: target.row, col: target.col)
            } else if let targetIndex = finalReorderIndex, availableRack.count > 1 {
                moveRackTile(tileId: tileId, toVisualIndex: targetIndex)
            }

        case .board(let fromRow, let fromCol):
            if let target {
                if isFree(row: target.row, col: target.col) {
                    moveTentativeTile(fromRow: fromRow, fromCol: fromCol, toRow: target.row, toCol: target.col)
                }
            } else {
                // Dropped outside board — return tile to rack
                removeTentativeTile(atRow: fromRow, col: fromCol)
            }
        }
    }

    /// Whether a tile can be put on this square: it is on the board and nothing is there yet.
    private func isFree(row: Int, col: Int) -> Bool {
        guard row >= 0, row < board.count, col >= 0, col < board[row].count else { return false }
        return board[row][col].letter == nil && tentativeLetterAt(row: row, col: col) == nil
    }

    /// Put a rack tile on a free square. For a blank, first ask which letter it stands for.
    private func place(_ tile: TileModel, row: Int, col: Int) {
        if tile.isBlank {
            pendingBlankRow = row
            pendingBlankCol = col
            activeSheet = .blankPicker
        } else {
            placeTile(letter: tile.letter, isBlank: false, atRow: row, col: col)
        }
    }

    // VoiceOver cannot drag. Its users double-tap a rack tile to pick it up, then a square.

    func togglePickedUp(_ tile: TileModel) {
        guard canPlaceTiles else { return }
        pickedUpTileID = pickedUpTileID == tile.id ? nil : tile.id
    }

    /// Puts the picked-up tile on a square, or takes back a tile that was put there this turn.
    func activateSquare(row: Int, col: Int) {
        guard canPlaceTiles else { return }
        if tentativeLetterAt(row: row, col: col) != nil {
            removeTentativeTile(atRow: row, col: col)
        } else if let tile = availableRack.first(where: { $0.id == pickedUpTileID }), isFree(row: row, col: col) {
            pickedUpTileID = nil
            place(tile, row: row, col: col)
        }
    }

    func placeBlankAs(letter: String) {
        // A poll/turn-event reload can fire resetTransientInteractionState (pendingBlank
        // → -1) while the picker is dismissing; an in-flight button tap must not then
        // place at (-1,-1).
        guard pendingBlankRow >= 0, pendingBlankCol >= 0 else {
            activeSheet = nil
            return
        }
        placeTile(letter: letter, isBlank: true, atRow: pendingBlankRow, col: pendingBlankCol)
        activeSheet = nil
    }

    func placeTile(letter: String, isBlank: Bool, atRow row: Int, col: Int) {
        // Check again: the board can be reloaded while the blank picker is up.
        guard isFree(row: row, col: col) else { return }

        tentativePlacements.append(TilePlacement(row: row, col: col, letter: letter, isBlank: isBlank))
        updateAvailableRack()
        validateTentativeMove()
    }

    func removeTentativeTile(atRow row: Int, col: Int) {
        tentativePlacements.removeAll { $0.row == row && $0.col == col }
        updateAvailableRack()
        validateTentativeMove()
    }

    func clearTentativePlacements() {
        tentativePlacements = []
        updateAvailableRack()
        isTentativeMoveValid = false
        tentativeMoveScore = 0
        tentativeMoveString = nil
    }

    private func moveTentativeTile(fromRow: Int, fromCol: Int, toRow: Int, toCol: Int) {
        guard let idx = tentativePlacements.firstIndex(where: { $0.row == fromRow && $0.col == fromCol }) else { return }
        guard isFree(row: toRow, col: toCol) else { return }

        let old = tentativePlacements[idx]
        tentativePlacements[idx] = TilePlacement(row: toRow, col: toCol, letter: old.letter, isBlank: old.isBlank)
        validateTentativeMove()
    }

    private func validateTentativeMove() {
        guard !tentativePlacements.isEmpty else {
            isTentativeMoveValid = false
            tentativeMoveScore = 0
            tentativeMoveString = nil
            return
        }

        if let moveStr = buildMoveString() {
            tentativeMoveString = moveStr
            let validity = bridge.validateMove(moveStr)
            let isHypothetical = gameMode == .multiplayer && !isLocalPlayerTurn
            if isHypothetical {
                // Ignore rack check (bit 0x0001) for hypothetical moves
                isTentativeMoveValid = (validity & ~0x0001) == 0
                tentativeMoveScore = isTentativeMoveValid ? Int(bridge.scoreMoveStringIgnoringRack(moveStr)) : 0
            } else {
                isTentativeMoveValid = (validity == 0)
                tentativeMoveScore = isTentativeMoveValid ? Int(bridge.scoreMove(moveStr)) : 0
            }
            print("[Validate] '\(moveStr)' -> validity=\(validity) valid=\(isTentativeMoveValid) score=\(tentativeMoveScore) hypothetical=\(isHypothetical)")
        } else {
            tentativeMoveString = nil
            isTentativeMoveValid = false
            tentativeMoveScore = 0
            print("[Validate] Could not build move string from \(tentativePlacements.count) tiles")
        }
    }

    func tentativeLetterAt(row: Int, col: Int) -> TilePlacement? {
        tentativePlacements.first { $0.row == row && $0.col == col }
    }

    func commitTentativeMove() {
        guard !tentativePlacements.isEmpty else { return }
        guard canCommitCurrentTurn else {
            showError("It is not your turn")
            return
        }

        guard let moveString = buildMoveString() else {
            showError("Invalid tile placement — tiles must be in a line")
            return
        }

        print("[QuackleEngine] Committing move: \(moveString)")

        // Defer commit to avoid SwiftUI mutation during render
        Task {
            // A second tap on Submit, or a move from the opponent, may have come in between.
            guard self.canCommitCurrentTurn, !self.tentativePlacements.isEmpty else { return }
            if self.bridge.commitMove(moveString) {
                self.finishLocalMove()
            } else {
                self.showError("Invalid move: \(moveString)")
            }
        }
    }

    /// The local player's move, exchange or pass is in the bridge. Show the new position and
    /// hand the turn over.
    private func finishLocalMove() {
        resetTransientInteractionState()
        clearTentativePlacements()
        refreshState()
        switch gameMode {
        case .multiplayer: onMultiplayerMoveCommitted?()
        case .ai: triggerAIIfNeeded()
        }
    }

    private func buildMoveString() -> String? {
        guard !tentativePlacements.isEmpty else { return nil }

        let sorted = tentativePlacements.sorted { a, b in
            if a.row == b.row { return a.col < b.col }
            return a.row < b.row
        }

        // Determine direction
        let horizontal: Bool
        if sorted.count == 1 {
            // A single tile: the direction in which it has neighbours. The score and the words
            // that are checked are the same either way, but the move list shows the main word.
            let (row, col) = (sorted[0].row, sorted[0].col)
            func isTaken(_ r: Int, _ c: Int) -> Bool {
                board.indices.contains(r) && board[r].indices.contains(c) && board[r][c].letter != nil
            }
            let beside = isTaken(row, col - 1) || isTaken(row, col + 1)
            horizontal = beside || !(isTaken(row - 1, col) || isTaken(row + 1, col))
        } else {
            let sameRow = sorted.allSatisfy { $0.row == sorted[0].row }
            let sameCol = sorted.allSatisfy { $0.col == sorted[0].col }
            if sameRow { horizontal = true }
            else if sameCol { horizontal = false }
            else { return nil } // tiles not in a line
        }

        // Find the full extent of the word (including board tiles between placements)
        let startRow: Int
        let startCol: Int

        if horizontal {
            let row = sorted[0].row
            let minCol = sorted.map { $0.col }.min()!
            let maxCol = sorted.map { $0.col }.max()!

            // Extend left to include adjacent board tiles
            var sc = minCol
            while sc > 0 && board[row][sc - 1].letter != nil { sc -= 1 }
            startRow = row
            startCol = sc

            // Extend right
            var ec = maxCol
            while ec < board[0].count - 1 && board[row][ec + 1].letter != nil { ec += 1 }

            // Build word
            var word = ""
            for c in sc...ec {
                let matchRow = row
                let matchCol = c
                if let placement = tentativePlacements.first(where: { $0.row == matchRow && $0.col == matchCol }) {
                    // Blank tiles use lowercase
                    word += placement.isBlank ? placement.letter.lowercased() : placement.letter
                } else if board[row][c].letter != nil {
                    // Already on board: use played-through marker
                    word += "."
                } else {
                    return nil // gap in the word
                }
            }

            // Position string: row (1-indexed) + column letter, e.g. "8H"
            guard let scalar = UnicodeScalar(65 + startCol) else { return nil }
            let colLetter = String(scalar)
            let posString = "\(startRow + 1)\(colLetter)"
            return "\(posString) \(word)"

        } else {
            let col = sorted[0].col
            let minRow = sorted.map { $0.row }.min()!
            let maxRow = sorted.map { $0.row }.max()!

            // Extend up
            var sr = minRow
            while sr > 0 && board[sr - 1][col].letter != nil { sr -= 1 }
            startRow = sr
            startCol = col

            // Extend down
            var er = maxRow
            while er < board.count - 1 && board[er + 1][col].letter != nil { er += 1 }

            // Build word
            var word = ""
            for r in sr...er {
                let matchRow = r
                let matchCol = col
                if let placement = tentativePlacements.first(where: { $0.row == matchRow && $0.col == matchCol }) {
                    word += placement.isBlank ? placement.letter.lowercased() : placement.letter
                } else if board[r][col].letter != nil {
                    word += "."
                } else {
                    return nil
                }
            }

            // Vertical: column letter + row, e.g. "H8"
            guard let scalar = UnicodeScalar(65 + startCol) else { return nil }
            let colLetter = String(scalar)
            let posString = "\(colLetter)\(startRow + 1)"
            return "\(posString) \(word)"
        }
    }

    private func updateAvailableRack() {
        var remaining = rack
        for placement in tentativePlacements {
            if let idx = remaining.firstIndex(where: {
                (placement.isBlank && $0.isBlank) ||
                (!placement.isBlank && $0.letter == placement.letter && !$0.isBlank)
            }) {
                remaining.remove(at: idx)
            }
        }
        availableRack = remaining
    }

    // MARK: - Skill Level

    // Maps a skill level (0-1) to NormalPlayer parameters
    // Low (0): δ=20, σ=8 — loses ~20 points/turn, very erratic
    // Medium (0.5): δ=10, σ=6 — loses ~10 points/turn
    // High (1): δ=2, σ=2 — near-perfect play
    var skillMeanLoss: Double { Self.meanLoss(atSkill: skillLevel) }
    var skillStdDev: Double { Self.stdDev(atSkill: skillLevel) }

    private static func meanLoss(atSkill skill: Double) -> Double {
        skillCurve(skill, low: 20.0, medium: 10.0, high: 2.0)
    }

    private static func stdDev(atSkill skill: Double) -> Double {
        skillCurve(skill, low: 8.0, medium: 6.0, high: 2.0)
    }

    private static func skillCurve(_ skill: Double, low: Double, medium: Double, high: Double) -> Double {
        let clamped = min(max(skill, 0.0), 1.0)
        if clamped <= 0.5 {
            return low + ((medium - low) * (clamped / 0.5))
        }
        return medium + ((high - medium) * ((clamped - 0.5) / 0.5))
    }

    // MARK: - History

    /// Read the bridge's history (which only has moves since last restore)
    /// and append any new entries to the accumulated moveHistory. Used by BOTH
    /// AI and multiplayer modes — a full-replace would lose pre-restore history.
    private func appendLatestMoveToHistory() {
        for entry in bridge.moveHistory() {
            let index = Int(entry.playerIndex)
            let turn = Int(entry.turn)
            // Dedup on (turn, playerIndex); legacy entries have no index, so go by the name.
            let exists = moveHistory.contains { e in
                e.turn == turn && (e.playerIndex >= 0 ? e.playerIndex == index : e.playerName == entry.playerName)
            }
            guard !exists else { continue }
            // The bonus for unplayed tiles is only in the final score.
            let total = entry.isEndBonus ? bridge.finalScore(forPlayerIndex: entry.playerIndex)
                                         : bridge.score(forPlayerIndex: entry.playerIndex)
            moveHistory.append(MoveHistoryEntry(
                turn: turn,
                playerIndex: index,
                playerName: entry.playerName,
                moveDescription: entry.moveDescription,
                score: Int(entry.score),
                totalScore: Int(total)
            ))
        }
    }

    func showMoveHistory() {
        // moveHistory is accumulated incrementally in both modes (appendLatestMoveToHistory),
        // so no full-replace refresh here — that would drop pre-restore history.
        activeSheet = .history
    }

    /// Tells the player that the opponent has just exchanged tiles or passed, because the board
    /// does not show it. (In Scrabble the number of exchanged tiles is no secret, only which ones
    /// they were.) Nil after any other move. It comes from the move list, so it is still there
    /// after a restart and on the player's other devices.
    var opponentsExchangeOrPass: String? {
        guard isLocalPlayerTurn, !isGameOver, let last = moveHistory.last, last.playerIndex != localIndex else { return nil }
        let opponent = gameMode == .ai ? "The AI" : "They"
        switch last.moveDescription {  // written by describeMove in the bridge
        case "Pass": return "\(opponent) passed"
        case let text where text.hasPrefix("Exchanged "): return "\(opponent) \(text.lowercased())"
        default: return nil
        }
    }

    // MARK: - Top Moves

    func generateTopMoves() {
        guard canCommitCurrentTurn else { return }  // the AI may be using the bridge
        topMoves = kibitz(count: 50)
        activeSheet = .topMoves
    }

    // MARK: - Shuffle

    func shuffleRack() {
        rack.shuffle()
        updateAvailableRack()
    }

    // MARK: - Exchange

    func enterExchangeMode() {
        resetTransientInteractionState()
        clearTentativePlacements()
        isExchangeMode = true
    }

    func cancelExchange() {
        isExchangeMode = false
        exchangeSelectedIds = []
    }

    func toggleExchangeTile(_ tile: TileModel) {
        if exchangeSelectedIds.contains(tile.id) {
            exchangeSelectedIds.remove(tile.id)
        } else {
            exchangeSelectedIds.insert(tile.id)
        }
    }

    func commitExchange() {
        guard !exchangeSelectedIds.isEmpty else { return }

        // Build the exchange string from selected tiles
        var letters = ""
        for tile in rack {
            if exchangeSelectedIds.contains(tile.id) {
                letters += tile.isBlank ? "?" : tile.letter
            }
        }
        exchangeTiles(letters)
    }

    func exchangeTiles(_ tiles: String) {
        guard canCommitCurrentTurn else {
            showError("It is not your turn")
            return
        }
        // The bridge refuses to exchange nothing, and to exchange anything when fewer than 7
        // tiles are left in the bag.
        guard bridge.commitExchange(withTiles: tiles) else {
            cancelExchange()
            showError(tiles.isEmpty ? "Choose the tiles to exchange first."
                                    : "Can't exchange — not enough tiles left in the bag.")
            return
        }
        finishLocalMove()
    }

    // MARK: - Pass

    func pass() {
        guard canCommitCurrentTurn else {
            showError("It is not your turn")
            return
        }
        guard bridge.commitPass() else {
            showError("Couldn't pass.")
            return
        }
        finishLocalMove()
    }

    // MARK: - The AI's turn

    private func triggerAIIfNeeded() {
        guard !isHumanTurn, !isGameOver, gameMode == .ai else { return }
        let bridge = self.bridge
        let queue = self.bridgeQueue
        let bingoKnowledge = min(max(self.bingoKnowledge, 0.0), 1.0)
        let gen = aiGeneration
        aiTriggerTask?.cancel()
        aiTriggerTask = Task {
            // Bail BEFORE enqueuing the bridge call if this task was already cancelled
            // / superseded (a new game started in the same tick) — don't even issue
            // haveComputerPlay against a game that's gone.
            guard !Task.isCancelled, gen == self.aiGeneration else { return }
            self.bridgeQueueBusy = true   // a compute is now actually on the queue
            let result = await withCheckedContinuation { (c: CheckedContinuation<QBMoveInfo?, Never>) in
                queue.async { c.resume(returning: bridge.haveComputerPlay(withBingoKnowledge: bingoKnowledge)) }
            }
            self.bridgeQueueBusy = false  // queue work done (resume runs after it returns)
            // Discard a stale result: a new game/restore (or cancellation) happened
            // while the AI was thinking, so this move belongs to a game that's gone.
            guard !Task.isCancelled, gen == self.aiGeneration else { return }
            if result == nil, !bridge.isGameOver(), !bridge.isCurrentPlayerHuman(), bridge.commitPass() {
                // Never seen to happen, but without this the game would wait for the AI forever.
                self.showError("The AI could not find a move, so it passed.")
            }
            // The AI's move is in the bridge. Save the game with it now, not after the
            // animation: the app may be closed in the meantime.
            self.recordPosition()
            if let result, result.moveType == 0, !result.placedTiles.isEmpty {
                let tiles = result.placedTiles.enumerated().map { i, t in
                    AIAnimTile(letter: t.letter, isBlank: t.isBlank, points: Int(t.points),
                               targetRow: Int(t.row), targetCol: Int(t.col), rackIndex: i)
                }
                self.animateMove(tiles) { self.refreshState() }
            } else {
                self.refreshState()
            }
        }
    }

    func rackPositionForIndex(_ index: Int, tileWidth: CGFloat, spacing: CGFloat, totalCount: Int) -> CGPoint {
        let totalWidth = CGFloat(totalCount) * tileWidth + CGFloat(totalCount - 1) * spacing
        let startX = opponentRackOrigin.x - totalWidth / 2
        return CGPoint(
            x: startX + CGFloat(index) * (tileWidth + spacing) + tileWidth / 2,
            y: opponentRackOrigin.y
        )
    }

    /// Show the opponent's tiles moving from the rack to the board, then call `completion`.
    private func animateMove(_ tiles: [AIAnimTile], then completion: @escaping () -> Void = {}) {
        guard animatesMoves else {
            completion()
            return
        }
        aiAnimTiles = tiles
        aiAnimPhase = 0
        isAnimatingAIMove = true

        // Phase 0: face-down at rack → Phase 1: flip face-up in rack → Phase 2: fly to board
        animationTask?.cancel()
        animationTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.4)) {
                self.aiAnimPhase = 1  // flip in place
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.5)) {
                self.aiAnimPhase = 2  // fly to board
            }
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            self.isAnimatingAIMove = false
            self.aiAnimTiles = []
            self.aiAnimPhase = 0
            completion()
        }
    }

    func kibitz(count: Int = 15) -> [MoveModel] {
        let moves = bridge.kibitzMoves(Int32(count))
        return moves.map { info in
            MoveModel(
                description: info.moveDescription,
                score: Int(info.score),
                equity: info.equity
            )
        }
    }

    // MARK: - Reading the position

    /// The position in the bridge, read in one go so that the board, the racks and the bag
    /// belong together. The `board` on screen will not do for this: it lags behind while an
    /// opponent's tiles are flying in.
    private struct Position {
        let names: [String]
        let scores: [Int]
        let racks: [[String]]
        let board: [[SavedTile?]]
        let bag: [String]
        let currentPlayerIndex: Int
        let turnNumber: Int
        let scorelessTurns: Int
        let isGameOver: Bool
    }

    /// Nil if the bridge holds no game.
    private func readPosition() -> Position? {
        let players = 0..<Int32(bridge.numberOfPlayers())
        guard players.count == 2 else { return nil }
        let over = bridge.isGameOver()
        return Position(
            names: players.map { bridge.name(forPlayerIndex: $0) },
            // Once the game is over, take the score with the bonus for unplayed tiles. The
            // bridge can only work that out right after the last move, not after a restore.
            scores: players.map { Int(over ? bridge.finalScore(forPlayerIndex: $0) : bridge.score(forPlayerIndex: $0)) },
            racks: players.map { bridge.rack(forPlayerIndex: $0) as [String] },
            board: (0..<bridge.boardRows()).map { row in
                (0..<bridge.boardCols()).map { col in
                    guard !bridge.isVacant(atRow: row, col: col) else { return nil }
                    let letter = bridge.letter(atRow: row, col: col)
                    // Never let a "." (the played-thru mark) through as a tile: restoring it
                    // would corrupt the board.
                    guard !letter.isEmpty, letter != "." else { return nil }
                    return SavedTile(letter: letter, isBlank: bridge.isBlank(atRow: row, col: col))
                }
            },
            bag: bridge.bagTiles() as [String],
            currentPlayerIndex: Int(bridge.currentPlayerIndex()),
            turnNumber: Int(bridge.turnNumber()),
            scorelessTurns: Int(bridge.scorelessTurns()),
            isGameOver: over
        )
    }

    /// Bring everything that is kept about the game up to date with the bridge: the move list,
    /// the saved AI game and, once the game is over, Game History.
    @discardableResult
    private func recordPosition() -> Position? {
        appendLatestMoveToHistory()  // before saving, or the save would lack the last move
        guard let position = readPosition() else { return nil }
        save(position)
        archiveIfOver(position)
        return position
    }

    private func refreshState() {
        // INVARIANT: refreshState reads the C++ _game on the MainActor and must NOT run while
        // `haveComputerPlay` is actively executing on bridgeQueue. This is guaranteed by
        // call-site discipline, NOT by a `!bridgeQueueBusy` guard: bridgeQueueBusy can be
        // (correctly) stale-true here — e.g. inside loadSavedGame, where withBridgeSync has
        // already drained the queue (so _game is stable) but the AI task's continuation that
        // clears the flag hasn't run yet because the MainActor is busy with the load. A
        // `!bridgeQueueBusy` early-return would then wrongly SKIP the post-restore refresh.
        // So: keep callers off the compute window (every destructive path calls
        // cancelAIWork()+withBridgeSync first), and do not gate this on bridgeQueueBusy.
        guard let position = recordPosition() else { return }

        board = position.board.enumerated().map { row, tiles in
            tiles.enumerated().map { col, tile in
                SquareModel(letter: tile?.letter, isBlank: tile?.isBlank ?? false, bonus: bonus(row: row, col: col))
            }
        }
        players = zip(position.names, position.scores).map { PlayerModel(name: $0, score: $1) }
        currentPlayerName = position.names[position.currentPlayerIndex]
        isGameOver = position.isGameOver
        tilesInBag = position.bag.count
        turnNumber = position.turnNumber

        humanFirst = position.names[0] == "You"  // means nothing in an online game
        isLocalPlayerTurn = position.currentPlayerIndex == localIndex
        isHumanTurn = gameMode == .multiplayer || isLocalPlayerTurn
        opponentTileCount = position.racks[1 - localIndex].count
        updateRack(to: position.racks[localIndex])

        if gameMode == .ai, isGameOver {
            let mine = position.scores[localIndex], theirs = position.scores[1 - localIndex]
            gameResultMessage = mine > theirs ? "You won!" : mine < theirs ? "The AI won." : "Tie game."
        }
    }

    private func bonus(row: Int, col: Int) -> BonusType {
        switch (bridge.wordMultiplier(atRow: Int32(row), col: Int32(col)),
                bridge.letterMultiplier(atRow: Int32(row), col: Int32(col))) {
        case (3, _): return .tripleWord
        case (2, _): return .doubleWord
        case (_, 3): return .tripleLetter
        case (_, 2): return .doubleLetter
        default: return .none
        }
    }

    /// Put these tiles on the rack. The ones that are already there stay where they are, so
    /// the player's own order survives a move; new ones go to the end.
    private func updateRack(to letters: [String]) {
        var newLetters = letters
        let kept = rack.filter { tile in
            guard let i = newLetters.firstIndex(of: tile.letter) else { return false }
            newLetters.remove(at: i)
            return true
        }
        rack = kept + newLetters.map { letter in
            TileModel(letter: letter, points: TileModel.tilePoints[letter] ?? 0, isBlank: letter == "?")
        }
        updateAvailableRack()
    }

    /// Add the finished game to Game History, once.
    private func archiveIfOver(_ position: Position) {
        guard position.isGameOver, let store = historyStore else { return }
        let isOnline = loadedGame == .online
        // Online games dedup by the stable matchID — so the opponent ENDING the game still
        // archives it on this device the first time we see it over, while reloads and the
        // user's other devices don't duplicate it. AI games have no stable id, so a
        // once-per-session flag prevents re-archiving on reload instead.
        if isOnline {
            guard !multiplayerMatchID.isEmpty, !store.contains(multiplayerMatchID) else { return }
        } else {
            guard !hasRecordedGameOver else { return }
            hasRecordedGameOver = true
        }
        let me = isOnline ? localPlayerIndex : (position.names[0] == "You" ? 0 : 1)
        let record = GameRecord(
            id: isOnline ? multiplayerMatchID : UUID().uuidString,
            date: Date(),
            isOnline: isOnline,
            localName: position.names[me],
            opponentName: position.names[1 - me],
            localScore: position.scores[me],
            opponentScore: position.scores[1 - me],
            board: GameRecord.encodeBoard(position.board),
            cols: position.board.first?.count ?? 0
        )
        store.record(record)
        print("[QuackleEngine] Archived finished game: \(record.localName) \(record.localScore)–\(record.opponentScore) \(record.opponentName) [\(record.result.rawValue)]")
    }

    // MARK: - Save/Restore

    /// Save the AI game. Nothing happens during an online game: Game Center keeps that one.
    func saveGameState() {
        // haveComputerPlay is changing the position right now. The game was saved just before
        // the AI started, and will be again as soon as it has moved.
        guard !bridgeQueueBusy, let position = readPosition() else { return }
        save(position)
    }

    private func save(_ position: Position) {
        // Not `gameMode`: that is already .ai when an online game has just been left.
        guard loadedGame == .ai else { return }
        let state = SavedGameState(
            humanFirst: position.names[0] == "You",
            skillLevel: gameSkillLevel,
            bingoKnowledge: bingoKnowledge,
            board: position.board,
            players: position.names.indices.map { i in
                SavedPlayer(name: position.names[i], isHuman: position.names[i] == "You",
                            score: position.scores[i], rack: position.racks[i])
            },
            bag: position.bag,
            isGameOver: position.isGameOver,
            isHumanTurn: position.names[position.currentPlayerIndex] == "You",
            scorelessTurns: position.scorelessTurns,
            turnNumber: position.turnNumber,
            moveHistory: moveHistory
        )
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: Self.savedGameKey)
        }
    }

    private func savedGame() -> SavedGameState? {
        defaults.data(forKey: Self.savedGameKey).flatMap { try? JSONDecoder().decode(SavedGameState.self, from: $0) }
    }

    /// The AI game that the start screen offers to continue, if there is one.
    func unfinishedAIGame() -> SavedGameState? {
        guard let game = savedGame(), game.isComplete, !game.isGameOver, game.players.count == 2 else { return nil }
        return game
    }

    func loadSavedGame() -> Bool {
        guard let state = savedGame() else { return false }

        // Up to version 1.0 build 3 the settings were kept only in the saved game.
        if defaults.object(forKey: Self.skillLevelKey) == nil { skillLevel = state.skillLevel }
        if defaults.object(forKey: Self.bingoKnowledgeKey) == nil { bingoKnowledge = state.bingoKnowledge }

        // Tile-conservation guard: a valid English position ALWAYS has exactly 100 tiles
        // distributed across bag + board + racks. An older binary could persist a
        // split-brain save (e.g. a fresh 86-tile bag alongside a populated board and
        // played-thru "." cells). Such a save can never restore to a coherent board —
        // discard it and fall back to a new game rather than present a broken one.
        guard state.isComplete else {
            print("[QuackleEngine] Saved game does not have 100 tiles — discarding corrupt save")
            defaults.removeObject(forKey: Self.savedGameKey)
            return false
        }

        prepareForGame(sameAsBefore: false)
        gameSkillLevel = state.skillLevel

        withBridgeSync {
            self.bridge.restoreGame(
                withHumanName: "You",
                humanFirst: state.humanFirst,
                aiMeanLoss: Self.meanLoss(atSkill: state.skillLevel),
                aiStdDev: Self.stdDev(atSkill: state.skillLevel),
                boardLetters: Self.letters(of: state.board),
                boardBlanks: Self.blanks(of: state.board),
                playerScores: state.players.map { NSNumber(value: $0.score) },
                playerRacks: state.players.map { $0.rack },
                bagTiles: state.bag,
                currentPlayerIsHuman: state.isHumanTurn,
                scorelessTurns: Int32(state.scorelessTurns),
                currentTurnNumber: Int32(state.turnNumber),
                gameOver: state.isGameOver
            )
        }

        // The bridge fails closed (deletes the half-built game) if the restore threw.
        // Detect that and discard the corrupt save rather than presenting a broken board.
        guard bridge.numberOfPlayers() == 2 else {
            print("[QuackleEngine] Restore produced no game — discarding corrupt saved game")
            loadedGame = .none
            defaults.removeObject(forKey: Self.savedGameKey)
            return false
        }

        loadedGame = .ai
        gameMode = .ai
        showModeSelection = false
        moveHistory = state.moveHistory
        // Reloading an already-finished game must NOT re-archive it; a still-live game
        // will archive when it actually ends.
        hasRecordedGameOver = state.isGameOver
        refreshState()
        triggerAISoon()

        print("[QuackleEngine] Restored saved game")
        return true
    }

    private static func letters(of board: [[SavedTile?]]) -> [[String]] {
        board.map { row in row.map { $0?.letter ?? "" } }
    }

    private static func blanks(of board: [[SavedTile?]]) -> [[NSNumber]] {
        board.map { row in row.map { NSNumber(value: $0?.isBlank ?? false) } }
    }

    // MARK: - Game Switching

    /// Go to the AI game: the one still in the bridge, or else the saved one, or a new one.
    func switchToAIGame() {
        if loadedGame == .ai {
            gameMode = .ai
            showModeSelection = false
        } else if !loadSavedGame() {
            startNewGame()
        }
    }

    /// Leave online play for the start screen. The online game stays in the bridge until
    /// another game is loaded, which is why `loadedGame` does not change here.
    func leaveOnlineGame() {
        prepareForGame(sameAsBefore: true)
        gameMode = .ai
        isGameOver = false
        showModeSelection = true
    }

    /// Clear the board while an online game waits for its first position to arrive.
    func showWaitingForOnlineGame() {
        prepareForGame(sameAsBefore: false)
        loadedGame = .none
        gameMode = .multiplayer
        showModeSelection = false
        isGameOver = false
        board = []
        players = []
        moveHistory = []
    }

    // MARK: - Multiplayer

    func startMultiplayerGame(
        player1Name: String,
        player2Name: String,
        localPlayerIndex: Int,
        player1GameCenterID: String,
        player2GameCenterID: String,
        matchID: String
    ) {
        // Switching from an AI game (possibly mid-AI-think) — invalidate AI work and
        // serialize the destructive bridge call behind any in-flight compute.
        prepareForGame(sameAsBefore: false)
        withBridgeSync { self.bridge.startNewTwoHumanGame(withPlayer1: player1Name, player2: player2Name) }
        guard bridge.numberOfPlayers() == 2 else {
            showBridgeFailure("Could not start a new game.")
            return
        }
        loadedGame = .online
        gameMode = .multiplayer
        showModeSelection = false
        self.localPlayerIndex = localPlayerIndex
        multiplayerMatchID = matchID
        multiplayerPlayer1ID = player1GameCenterID
        multiplayerPlayer2ID = player2GameCenterID
        moveHistory = []
        refreshState()
    }

    /// Structural integrity check for incoming multiplayer match data, run BEFORE the
    /// destructive restoreTwoHumanGame. A valid CSW19 two-human position is a 15×15 board,
    /// exactly two scores and two racks, a current player index of 0 or 1, and exactly 100
    /// tiles across bag + board(real letters) + racks. Match data is normally the app's own
    /// trusted exportMultiplayerState output, so this only fires on a producer bug or
    /// storage/transit corruption — but it's the half that actually preserves the visible game
    /// from bad incoming data (the post-restore check below can only detect already-done damage).
    /// Mirrors the tile-conservation guard loadSavedGame applies to local AI saves.
    /// `nonisolated` (pure, reads only its argument) so it's unit-testable off the MainActor.
    nonisolated static func isStructurallyValidMultiplayerState(_ state: MultiplayerGameState) -> Bool {
        guard state.board.count == 15, state.board.allSatisfy({ $0.count == 15 }) else { return false }
        guard state.playerScores.count == 2, state.playerRacks.count == 2 else { return false }
        guard state.currentPlayerIndex == 0 || state.currentPlayerIndex == 1 else { return false }
        let rackTiles = state.playerRacks.reduce(0) { $0 + $1.count }
        return state.bag.count + SavedTile.count(on: state.board) + rackTiles == 100
    }

    func loadMultiplayerState(_ state: MultiplayerGameState, localPlayerIndex: Int, matchID: String) {
        // Preflight integrity check BEFORE the destructive restore below: restoreTwoHumanGame
        // mutates (and on a throw deletes) the C++ _game, so once we enter it the currently
        // visible game is gone. Reject structurally impossible incoming match data here — while
        // the current game is still intact — rather than only detecting the damage afterward.
        guard Self.isStructurallyValidMultiplayerState(state) else {
            print("[QuackleEngine] Rejected structurally invalid multiplayer state for match \(matchID) — keeping current game")
            showError("Failed to load game state")
            return
        }
        let isSameVisibleMatch = gameMode == .multiplayer && loadedGame == .online
            && multiplayerMatchID == matchID && !board.isEmpty
        // Switching from an AI game (possibly mid-AI-think) — invalidate AI work so the
        // destructive restore below can't race an in-flight haveComputerPlay. A reload
        // (opponent move / cross-device sync) must also not leave orphaned exchange/drag/
        // blank-picker UI pointing at now-stale tiles.
        prepareForGame(sameAsBefore: isSameVisibleMatch)
        // Detect newly placed tiles by comparing incoming board with current board
        var newTiles: [AIAnimTile] = []
        let isOpponentMove = state.currentPlayerIndex == localPlayerIndex  // it's now our turn = opponent just moved
        if isOpponentMove && isSameVisibleMatch {
            var tileIndex = 0
            for row in 0..<state.board.count {
                for col in 0..<state.board[row].count {
                    if let tile = state.board[row][col] {
                        let wasEmpty = row < board.count && col < board[row].count && board[row][col].letter == nil
                        if wasEmpty {
                            let pts = tile.isBlank ? 0 : (TileModel.tilePoints[tile.letter] ?? 0)
                            newTiles.append(AIAnimTile(
                                letter: tile.letter,
                                isBlank: tile.isBlank,
                                points: pts,
                                targetRow: row,
                                targetCol: col,
                                rackIndex: tileIndex
                            ))
                            tileIndex += 1
                        }
                    }
                }
            }
        }

        withBridgeSync {
            self.bridge.restoreTwoHumanGame(
                withPlayer1: state.player1DisplayName,
                player2: state.player2DisplayName,
                boardLetters: Self.letters(of: state.board),
                boardBlanks: Self.blanks(of: state.board),
                playerScores: state.playerScores.map { NSNumber(value: $0) },
                playerRacks: state.playerRacks,
                bagTiles: state.bag,
                currentPlayerIndex: Int32(state.currentPlayerIndex),
                currentTurnNumber: Int32(state.turnNumber),
                scorelessTurns: Int32(state.consecutiveScorelessTurns),
                gameOver: state.isGameOver
            )
        }

        // The bridge fails closed (deletes the half-built game) if restoreTwoHumanGame threw.
        // The preflight above already rejected structurally bad data while the old game was
        // intact; this catches a restore that passed preflight but still failed in the bridge,
        // so we surface an error instead of entering multiplayer mode over a nil game.
        guard bridge.numberOfPlayers() == 2 else {
            print("[QuackleEngine] restoreTwoHumanGame produced no game for match \(matchID) — aborting load")
            showBridgeFailure("Failed to load game state")
            return
        }

        loadedGame = .online
        gameMode = .multiplayer
        showModeSelection = false
        self.localPlayerIndex = localPlayerIndex
        multiplayerMatchID = matchID
        multiplayerPlayer1ID = state.player1GameCenterID
        multiplayerPlayer2ID = state.player2GameCenterID
        moveHistory = state.moveHistory
        refreshState()
        // Show the opponent's tiles flying in. BoardView leaves their squares empty meanwhile.
        if !newTiles.isEmpty { animateMove(newTiles) }
    }

    /// The online game as it is sent to Game Center. Nil if the bridge holds no online game.
    func exportMultiplayerState() -> MultiplayerGameState? {
        guard loadedGame == .online, let position = readPosition() else { return nil }
        return MultiplayerGameState(
            player1GameCenterID: multiplayerPlayer1ID,
            player2GameCenterID: multiplayerPlayer2ID,
            player1DisplayName: position.names[0],
            player2DisplayName: position.names[1],
            board: position.board,
            playerScores: position.scores,
            playerRacks: position.racks,
            bag: position.bag,
            currentPlayerIndex: position.currentPlayerIndex,
            turnNumber: position.turnNumber,
            moveHistory: moveHistory,
            isGameOver: position.isGameOver,
            consecutiveScorelessTurns: position.scorelessTurns
        )
    }
}

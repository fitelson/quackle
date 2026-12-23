import Foundation

@MainActor let playerB = FamilyMultiplayer.ownerID
@MainActor let playerA = FamilyMultiplayer.opponentID(for: playerB)!

/// What the player sees.
enum Screen: Equatable {
    case loading, start, waitingForGame
    case online(matchID: String, isOver: Bool, isMyTurn: Bool)
    case ai(isOver: Bool, isMyTurn: Bool)
}

struct PlacedTile {
    let row: Int, col: Int, letter: String, isBlank: Bool
}

/// A move that a player made in an online game.
struct MadeMove {
    let app: String, matchID: String, entry: MoveHistoryEntry
}
@MainActor var madeMoves: [MadeMove] = []

/// The app, open on one device: its engine, its GameCenterManager and its Game History, without
/// the views. The functions do what the buttons do.
@MainActor final class SimulatedApp {
    let launch: AppLaunch
    let engine: QuackleEngine
    let gameCenter: GameCenterManager
    let history: GameHistoryStore

    var device: SimulatedDevice { launch.device }
    var name: String { device.name }

    init(on device: SimulatedDevice) {
        let launch = AppLaunch(on: device)
        self.launch = launch
        engine = Current.$launch.withValue(launch) { QuackleEngine() }
        gameCenter = Current.$launch.withValue(launch) { GameCenterManager() }
        history = Current.$launch.withValue(launch) { GameHistoryStore() }
        engine.animatesMoves = false
        server.apps.append(self)
    }

    /// Runs some of the app's code as this launch.
    func run(_ body: @MainActor () -> Void) { Current.$launch.withValue(launch) { body() } }

    // MARK: What the views do

    /// As in QuackleScrabbleApp.
    func open() async {
        run {
            gameCenter.engine = engine
            engine.historyStore = history
            gameCenter.authenticate()
            engine.initialize()
        }
        while !engine.isInitialized { await pause(0.002) }
        run {
            _ = Task { await poll() }
            _ = Task { await readMessages() }
        }
    }

    /// As in GameView and WaitingForOpponentView.
    private func poll() async {
        while true {
            await wait(3)
            if launch.isClosed { return }
            switch screen {
            case .waitingForGame, .online(_, false, _): gameCenter.pollForMatchUpdate()
            default: break
            }
        }
    }

    /// The player reads every message at once.
    private func readMessages() async {
        while !launch.isClosed {
            if let text = engine.message?.text {
                device.messages.append(text)
                log("\(name)  MESSAGE: \(text)")
                checkMessage(text, on: self)
            }
            checkFinalBoard(of: self)
            engine.messageWasRead()
            await pause(0.005)
        }
    }

    // MARK: What the player sees

    var screen: Screen {
        if !engine.isInitialized { return .loading }
        if engine.showModeSelection { return .start }
        if engine.isWaitingForOnlineGame { return .waitingForGame }
        if engine.gameMode == .multiplayer {
            return .online(matchID: engine.multiplayerMatchID, isOver: engine.isGameOver, isMyTurn: engine.isLocalPlayerTurn)
        }
        return .ai(isOver: engine.isGameOver, isMyTurn: engine.isLocalPlayerTurn)
    }

    /// The match on the screen.
    var matchID: String? { if case .online(let id, _, _) = screen { return id } else { return nil } }
    /// It is the player's turn in the online game on the screen.
    var isOnTurn: Bool { if case .online(_, false, true) = screen { return true } else { return false } }
    /// The online game on the screen is over.
    var showsEnd: Bool { if case .online(_, true, _) = screen { return true } else { return false } }
    var showsAIGame: Bool { if case .ai = screen { return true } else { return false } }

    var result: String { engine.gameResultMessage ?? "" }
    var scores: [Int] { engine.players.map(\.score) }
    var moveIDs: [UUID] { engine.moveHistory.map(\.id) }
    var hasUnsentMove: Bool { gameCenter.hasUnsentMove }
    /// Game History, for example ["M1 312-287 Won"].
    var pastGames: [String] {
        history.games.map { "\($0.isOnline ? $0.id : "AI") \($0.localScore)-\($0.opponentScore) \($0.resultLabel)" }
    }
    func wasTold(_ part: String) -> Bool { device.messages.contains { $0.contains(part) } }

    /// The AI game as it is saved on the device.
    var savedAIGame: SavedGameState? {
        device.defaults.data(forKey: "savedGameState").flatMap { try? JSONDecoder().decode(SavedGameState.self, from: $0) }
    }

    var summary: String {
        "\(name): \(screen), scores \(scores), \(moveIDs.count) moves, unsent: \(hasUnsentMove), "
            + "\"\(gameCenter.playOnlineLabel)\", result \"\(result)\", Game History \(pastGames)"
    }

    // MARK: What the player does

    func tapPlayOnline() {
        guard gameCenter.canUseMultiplayer, !gameCenter.isFinding else { return }
        run { engine.saveGameState(); gameCenter.findOrCreateMatch() }
    }
    func tapNew() { run { engine.showModeSelection = true } }
    func tapBackWhileWaiting() { run { gameCenter.leaveMultiplayerToModeSelection(preserveMatch: true) } }
    func tapForfeit() { run { gameCenter.forfeitMatch() } }
    func tapAIGame() { run { engine.switchToAIGame() } }
    func startAIGame() async {
        run { engine.startNewGame() }
        await wait(3)
    }

    func goToBackground() { run { engine.cancelDrag(); engine.saveGameState() } }
    func comeToFront() { run { gameCenter.retryPendingTurn() } }
    func close() { launch.isClosed = true }

    /// The legal moves, best first.
    func legalMoves(_ count: Int = 200) -> [[PlacedTile]] {
        var moves: [[PlacedTile]] = []
        run { moves = engine.kibitz(count: count).compactMap { tiles(in: $0.description) } }
        return moves
    }

    func play(_ move: [PlacedTile]) {
        run {
            engine.clearTentativePlacements()
            for tile in move {
                engine.placeTile(letter: tile.letter, isBlank: tile.isBlank, atRow: tile.row, col: tile.col)
            }
            engine.commitTentativeMove()
        }
    }

    func pass() { run { engine.pass() } }

    func exchangeOneTile() {
        run {
            engine.enterExchangeMode()
            engine.toggleExchangeTile(engine.rack.randomElement(using: &random)!)
            engine.commitExchange()
        }
    }

    /// Makes the best move, or passes. Returns whether the move counts.
    @discardableResult func playBestMove() async -> Bool {
        await makeMove { if let best = legalMoves(5).first { play(best) } else { pass() } }
    }

    /// Makes one of the better moves; now and then an exchange.
    @discardableResult func playSomeMove() async -> Bool {
        await makeMove {
            if engine.tilesInBag >= 7, chance(0.05) {
                exchangeOneTile()
            } else if let move = legalMoves(30).randomElement(using: &random) {
                play(move)
            } else {
                pass()
            }
        }
    }

    private func makeMove(_ body: () -> Void) async -> Bool {
        let lastBefore = engine.moveHistory.last?.id, match = matchID
        body()
        await pause(0.004)
        guard matchID == match, let mine = engine.moveHistory.last(where: {
            $0.playerIndex == engine.localIndex && !$0.moveDescription.hasPrefix("Unplayed")
        }), mine.id != lastBefore else { return false }
        if let match {
            madeMoves.append(MadeMove(app: name, matchID: match, entry: mine))
            log("\(name)  plays \(mine.moveDescription) in \(match)")
        }
        return true
    }
}

/// The tiles that a move such as "8H SC(R)aB" lays: a letter in parentheses is already on the
/// board, and a small one is a blank. Nil for a pass or an exchange.
private func tiles(in description: String) -> [PlacedTile]? {
    let parts = description.split(separator: " ", maxSplits: 1)
    guard parts.count == 2, let first = parts[0].first, let last = parts[0].last else { return nil }
    let isHorizontal = first.isNumber  // "8H" is across, "H8" is down
    let column = isHorizontal ? last : first, row = isHorizontal ? parts[0].dropLast() : parts[0].dropFirst()
    guard let columnValue = column.asciiValue, (65...79).contains(columnValue), let rowNumber = Int(row) else { return nil }

    var tiles: [PlacedTile] = [], offset = 0, isOnBoard = false
    for character in parts[1] {
        switch character {
        case "(": isOnBoard = true
        case ")": isOnBoard = false
        default:
            if !isOnBoard && character != "." {
                tiles.append(PlacedTile(row: rowNumber - 1 + (isHorizontal ? 0 : offset),
                                        col: Int(columnValue) - 65 + (isHorizontal ? offset : 0),
                                        letter: character.uppercased(), isBlank: character.isLowercase))
            }
            offset += 1
        }
    }
    return tiles
}

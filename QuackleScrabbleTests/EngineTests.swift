import XCTest
@testable import Scrabble

/// Tests that play real games, through QuackleEngine and the C++ bridge.
///
/// The bridge holds one game at a time and is shared by the whole process. The app that hosts
/// the tests leaves it alone (see QuackleScrabbleApp.start). `launch` makes a new engine, as if
/// the app had been restarted; the engine from before must not be used after that. An AI that is
/// still thinking gets to finish first: each engine only waits for its own.
@MainActor
final class EngineTests: XCTestCase {
    private let suite = "EngineTests"
    /// Stands in for the app's own settings and saved game.
    private var defaults: RecordingDefaults!
    /// Stands in for iCloud, where Game History is kept.
    private let cloud = InMemoryKeyValueStore()
    private var lastLaunched: QuackleEngine?

    override func setUp() async throws {
        defaults = RecordingDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        // As after the first launch. (The first launch of a new build drops the saved game.)
        defaults.set(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, forKey: "lastAppBuild")
    }

    override func tearDown() async throws {
        try await letAIFinish()
        defaults.removePersistentDomain(forName: suite)
    }

    // MARK: - Helpers

    private struct Timeout: Error { let waitingFor: String }
    private struct LoadingFailed: Error { let reason: String }

    private func wait(for what: String, seconds: Double = 30, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { throw Timeout(waitingFor: what) }
            try await pause(0.005)
        }
    }

    private func pause(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func letAIFinish() async throws {
        guard let engine = lastLaunched else { return }
        lastLaunched = nil
        try await wait(for: "the AI") { engine.isHumanTurn || engine.isGameOver || engine.gameMode == .multiplayer }
    }

    private func launch() async throws -> QuackleEngine {
        try await letAIFinish()
        let engine = QuackleEngine(defaults: defaults)
        lastLaunched = engine
        engine.animatesMoves = false
        engine.historyStore = GameHistoryStore(store: cloud)
        engine.initialize()
        try await wait(for: "the dictionary") { engine.isInitialized || engine.loadingError != nil }
        guard engine.isInitialized else { throw LoadingFailed(reason: engine.loadingError ?? "") }
        XCTAssertNil(engine.message)
        return engine
    }

    private var savedData: Data? { defaults.data(forKey: "savedGameState") }

    private func savedGame() throws -> SavedGameState {
        try JSONDecoder().decode(SavedGameState.self, from: XCTUnwrap(savedData))
    }

    private var archive: [GameRecord] { GameHistoryStore(store: cloud).games }

    private static let allTiles = "AAAAAAAAABBCCDDDDEEEEEEEEEEEEFFGGGHHIIIIIIIIIJKLLLLMMNNNNNNOOOOOOOOPPQRRRRRRSSSSTTTTTTUUUUVVWWXYYZ??"

    /// A position with these racks and these words (across) on the board. The other tiles are in
    /// the bag. If `inBag` is given, only that many are, and the rest fill the top of the board.
    private func position(racks: [String], words: [(text: String, row: Int, col: Int)] = [], inBag: Int? = nil) throws
        -> (board: [[SavedTile?]], racks: [[String]], bag: [String]) {
        var left = Self.allTiles.map(String.init)
        XCTAssertEqual(left.count, 100)
        func take(_ letter: Character) throws -> String {
            left.remove(at: try XCTUnwrap(left.firstIndex(of: String(letter)), "not that many \(letter)s"))
        }
        var board = [[SavedTile?]](repeating: Array(repeating: nil, count: 15), count: 15)
        for word in words {
            for (i, letter) in word.text.enumerated() {
                board[word.row][word.col + i] = SavedTile(letter: try take(letter), isBlank: false)
            }
        }
        let racks = try racks.map { try $0.map(take) }
        var square = 0
        while left.count > inBag ?? 100 {
            let letter = left.removeFirst()
            board[square / 15][square % 15] = SavedTile(letter: letter == "?" ? "E" : letter, isBlank: letter == "?")
            square += 1
        }
        return (board, racks, left)
    }

    private func firstMoves(_ names: [String], scores: [Int]) -> [MoveHistoryEntry] {
        [0, 1].map {
            MoveHistoryEntry(turn: 1, playerIndex: $0, playerName: names[$0], moveDescription: "earlier moves",
                             score: scores[$0], totalScore: scores[$0])
        }
    }

    /// Save a game against the AI, for `launch` to find. The player is the one who moved first.
    private func saveGame(rack: String, aiRack: String, words: [(text: String, row: Int, col: Int)] = [],
                          inBag: Int? = nil, scores: [Int] = [0, 0], playersTurn: Bool = true,
                          scorelessTurns: Int = 0, skillLevel: Double = 0.5) throws {
        let p = try position(racks: [rack, aiRack], words: words, inBag: inBag)
        let game = SavedGameState(
            humanFirst: true, skillLevel: skillLevel, board: p.board,
            players: [SavedPlayer(name: "You", isHuman: true, score: scores[0], rack: p.racks[0]),
                      SavedPlayer(name: "AI", isHuman: false, score: scores[1], rack: p.racks[1])],
            bag: p.bag, isGameOver: false, isHumanTurn: playersTurn, scorelessTurns: scorelessTurns,
            turnNumber: 2, moveHistory: firstMoves(["You", "AI"], scores: scores))
        XCTAssertTrue(game.isComplete)
        defaults.set(try JSONEncoder().encode(game), forKey: "savedGameState")
    }

    /// An online game between Ann, who moved first, and Bob.
    private func onlineGame(racks: [String], words: [(text: String, row: Int, col: Int)] = [],
                            current: Int = 0) throws -> MultiplayerGameState {
        let p = try position(racks: racks, words: words)
        return MultiplayerGameState(
            player1GameCenterID: "G:ann", player2GameCenterID: "G:bob",
            player1DisplayName: "Ann", player2DisplayName: "Bob",
            board: p.board, playerScores: [0, 0], playerRacks: p.racks, bag: p.bag,
            currentPlayerIndex: current, turnNumber: 2, moveHistory: firstMoves(["Ann", "Bob"], scores: [0, 0]),
            isGameOver: false, consecutiveScorelessTurns: 0)
    }

    /// Put the tiles of a move such as "8F (HOUSE)S" on the board. The letters in brackets are
    /// there already.
    private func place(_ move: String, in engine: QuackleEngine) throws {
        let parts = move.split(separator: " ")
        let across = try XCTUnwrap(parts[0].first).isNumber
        var row = try XCTUnwrap(Int(parts[0].filter(\.isNumber))) - 1
        var col = Int(try XCTUnwrap(parts[0].first(where: \.isLetter)?.asciiValue)) - 65
        var isOnBoard = false
        for letter in parts[1] {
            if letter == "(" || letter == ")" {
                isOnBoard = letter == "("
                continue
            }
            if !isOnBoard {
                engine.placeTile(letter: letter.uppercased(), isBlank: letter.isLowercase, atRow: row, col: col)
            }
            if across { col += 1 } else { row += 1 }
        }
    }

    /// Make the best move, and check that it scores what was promised.
    private func makeBestMove(in engine: QuackleEngine) async throws {
        let moves = engine.moveHistory.count
        let best = try XCTUnwrap(engine.kibitz(count: 1).first)
        if best.description == "Pass" {
            engine.pass()
        } else if best.description.hasPrefix("Exch: ") {
            engine.exchangeTiles(String(best.description.dropFirst(6)))
        } else {
            try place(best.description, in: engine)
            XCTAssertTrue(engine.isTentativeMoveValid, best.description)
            XCTAssertEqual(engine.tentativeMoveScore, best.score, best.description)
            engine.commitTentativeMove()
        }
        try await wait(for: best.description) { engine.moveHistory.count > moves }
        XCTAssertNil(engine.message)
    }

    /// Play against the AI until the game ends. When it is the player's turn and n moves have
    /// been made, the app is restarted if `restart(n)` is true.
    private func finishGame(_ engine: QuackleEngine, restart: (Int) -> Bool) async throws -> QuackleEngine {
        var engine = engine
        for _ in 1...60 {
            try await wait(for: "the AI") { engine.isHumanTurn || engine.isGameOver }
            if engine.isGameOver { break }
            if restart(engine.moveHistory.count) {
                engine.saveGameState()
                let before = (try savedGame(), engine.players.map(\.score), engine.rack.map(\.letter).sorted(), engine.turnNumber)
                XCTAssertTrue(before.0.isComplete)
                engine = try await launch()
                let after = try savedGame()
                XCTAssertEqual(GameRecord.encodeBoard(after.board), GameRecord.encodeBoard(before.0.board))
                XCTAssertEqual(after.bag.sorted(), before.0.bag.sorted())
                XCTAssertEqual(after.moveHistory.map(\.id), before.0.moveHistory.map(\.id))
                XCTAssertEqual(engine.players.map(\.score), before.1)
                XCTAssertEqual(engine.rack.map(\.letter).sorted(), before.2)
                XCTAssertEqual(engine.turnNumber, before.3)
                XCTAssertTrue(engine.isHumanTurn)
            }
            try await makeBestMove(in: engine)
        }
        XCTAssertTrue(engine.isGameOver)
        return engine
    }

    /// A move changes the board, the bag and the rack of the player who makes it. Check that it
    /// does so correctly, and changes nothing else.
    private func checkMove(from a: Snapshot, to b: Snapshot, file: StaticString = #filePath, line: UInt = #line) {
        let moves = b.moves.dropFirst(a.moves.count).filter { !$0.moveDescription.hasPrefix("Unplayed tiles") }
        guard let move = moves.first else {
            XCTAssertEqual(b.racks.map { $0.sorted() }, a.racks.map { $0.sorted() }, file: file, line: line)
            XCTAssertEqual(b.bag.sorted(), a.bag.sorted(), file: file, line: line)
            return
        }
        XCTAssertEqual(moves.count, 1, file: file, line: line)
        let player = move.playerIndex, what = move.moveDescription
        XCTAssertEqual(b.racks[1 - player].sorted(), a.racks[1 - player].sorted(), "\(what) changed the opponent's rack",
                       file: file, line: line)
        var laid: [String] = []
        for (old, new) in zip(a.board.joined(), b.board.joined()) {
            if let old {
                XCTAssertEqual(old.letter, new?.letter, file: file, line: line)
            } else if let new {
                laid.append(new.isBlank ? "?" : new.letter)
            }
        }
        XCTAssertEqual((b.racks[player] + b.bag + laid).sorted(), (a.racks[player] + a.bag).sorted(), what, file: file, line: line)
        XCTAssertEqual(b.bag.count, max(0, a.bag.count - laid.count), what, file: file, line: line)
    }

    private func checkEveryMove(file: StaticString = #filePath, line: UInt = #line) throws {
        let games = try defaults.savedGames.map { Snapshot(try JSONDecoder().decode(SavedGameState.self, from: $0)) }
        XCTAssertGreaterThan(games.count, 10, file: file, line: line)
        for (a, b) in zip(games, games.dropFirst()) { checkMove(from: a, to: b, file: file, line: line) }
    }

    private func points(_ rack: [String]) -> Int {
        rack.reduce(0) { $0 + (TileModel.tilePoints[$1] ?? 0) }
    }

    /// The rows for the unplayed tiles must agree with what is left on the racks, and each
    /// player's rows in the move list must add up to the final score.
    private func checkEnd(racks: [[String]], scores: [Int], bag: [String], moves: [MoveHistoryEntry],
                          file: StaticString = #filePath, line: UInt = #line) {
        let wentOut = racks.firstIndex(of: [])
        if wentOut != nil { XCTAssertEqual(bag, [], file: file, line: line) }
        for i in 0..<2 {
            let rows = moves.filter { $0.playerIndex == i }
            let bonus = rows.filter { $0.moveDescription.hasPrefix("Unplayed tiles") }.map(\.score)
            // Whoever goes out gets the other's tiles twice. If nobody does, each loses their own.
            let expected = wentOut == nil ? [-points(racks[i])] : wentOut == i ? [2 * points(racks[1 - i])] : []
            XCTAssertEqual(bonus, expected, "racks \(racks)", file: file, line: line)
            XCTAssertEqual(rows.reduce(0) { $0 + $1.score }, scores[i], file: file, line: line)
            XCTAssertEqual(rows.last?.totalScore, scores[i], file: file, line: line)
        }
    }

    private func checkEnd(of game: SavedGameState, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(game.isGameOver, file: file, line: line)
        XCTAssertTrue(game.isComplete, file: file, line: line)
        checkEnd(racks: game.players.map(\.rack), scores: game.players.map(\.score), bag: game.bag,
                 moves: game.moveHistory, file: file, line: line)
    }

    // MARK: - Starting

    /// Without all of its tables the AI would still play, only less well. Nobody would notice.
    func testStrategyTablesAreLoaded() async throws {
        _ = try await launch()
        XCTAssertTrue(QuackleBridge.shared().initStage4LoadStrategy("csw19"))
    }

    /// A message that came while another was on screen used to be lost.
    func testMessagesComeOneAfterTheOther() async throws {
        let engine = try await launch()
        engine.showError("first")
        engine.showNotice("second")
        engine.showNotice("second")
        engine.startNewGame()
        XCTAssertEqual(engine.message, AlertMessage(title: "Error", text: "first"))
        engine.messageWasRead()
        XCTAssertNil(engine.message, "the first alert is still closing")
        engine.messageWasRead()
        try await wait(for: "the second message") { engine.message != nil }
        XCTAssertEqual(engine.message, AlertMessage(title: "Online Game", text: "second"))
        engine.messageWasRead()
        try await pause(0.7)
        XCTAssertNil(engine.message)
        engine.showError("third")
        XCTAssertEqual(engine.message?.text, "third", "at once, if there is no other")
    }

    // MARK: - Moves

    func testScoresAndDescriptions() async throws {
        try saveGame(rack: "HOUSE?Q", aiRack: "AEINRST")
        let engine = try await launch()

        try place("8D HOUSQ", in: engine)
        XCTAssertFalse(engine.isTentativeMoveValid)
        engine.clearTentativePlacements()

        try place("8D HOUSEs", in: engine)
        XCTAssertTrue(engine.isTentativeMoveValid)
        XCTAssertEqual(engine.tentativeMoveScore, 24)  // the H counts double, and so does the word
        engine.commitTentativeMove()
        engine.commitTentativeMove()  // a second tap on Submit does nothing
        try await wait(for: "the AI") { engine.isHumanTurn && engine.turnNumber == 3 }
        XCTAssertEqual(engine.moveHistory.filter { $0.turn == 2 }.map(\.playerIndex), [0, 1])
        XCTAssertEqual(engine.moveHistory.first { $0.turn == 2 }?.moveDescription, "8D HOUSEs")
        XCTAssertEqual(engine.players[0].score, 24)
    }

    /// Also when only one tile is laid: behind HOUSE, and below its E.
    func testLettersOnTheBoardAreInBrackets() async throws {
        // (Premium squares count only once.)
        for (row, col, score, description) in [(7, 8, 9, "8D (HOUSE)S"), (8, 7, 2, "H8 (E)S")] {
            try saveGame(rack: "SQVVWWX", aiRack: "AEINRST", words: [("HOUSE", 7, 3)])
            let engine = try await launch()
            engine.placeTile(letter: "S", isBlank: false, atRow: row, col: col)
            XCTAssertEqual(engine.tentativeMoveScore, score)
            engine.commitTentativeMove()
            try await wait(for: "the move") { engine.moveHistory.count > 2 }
            XCTAssertEqual(engine.moveHistory[2].moveDescription, description)
            try await wait(for: "the AI") { engine.isHumanTurn }  // its move is saved, too
        }
    }

    func testExchanges() async throws {
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", words: [("HI", 7, 7)])
        var engine = try await launch()

        engine.exchangeTiles("")
        XCTAssertEqual(engine.message?.text, "Choose the tiles to exchange first.")
        engine.messageWasRead()
        engine.exchangeTiles("Z")  // not on the rack
        try await wait(for: "a message") { engine.message != nil }
        XCTAssertTrue(engine.isHumanTurn)
        XCTAssertEqual(engine.moveHistory.count, 2)

        engine.enterExchangeMode()
        for tile in engine.rack where "QV".contains(tile.letter) { engine.toggleExchangeTile(tile) }
        engine.commitExchange()
        XCTAssertFalse(engine.isExchangeMode)
        XCTAssertEqual(engine.moveHistory.last?.moveDescription, "Exchanged 2 tiles")
        XCTAssertEqual(engine.rack.prefix(5).map(\.letter), ["H", "O", "U", "S", "E"], "the others stay where they were")
        try await wait(for: "the AI") { engine.isHumanTurn }

        // Not with fewer than 7 tiles in the bag.
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", inBag: 6)
        engine = try await launch()
        engine.exchangeTiles("QV")
        XCTAssertEqual(engine.message?.text, "Can't exchange — not enough tiles left in the bag.")
        XCTAssertTrue(engine.isHumanTurn)
    }

    /// Choosing tiles to exchange and then passing used to leave the exchange open.
    func testExchangeDoesNotStayOpenAfterAPass() async throws {
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", words: [("HI", 7, 7)])
        let engine = try await launch()
        engine.enterExchangeMode()
        engine.toggleExchangeTile(engine.rack[0])
        engine.pass()
        XCTAssertFalse(engine.isExchangeMode)
        XCTAssertTrue(engine.exchangeSelectedIds.isEmpty)
        try await wait(for: "the AI") { engine.isHumanTurn }
        XCTAssertFalse(engine.isExchangeMode)
    }

    /// The AI has no move here, so it exchanges tiles or passes. The player is told, because the
    /// board looks the same as before.
    func testAIsExchangeOrPassIsShown() async throws {
        try saveGame(rack: "HOUSEAV", aiRack: "BCDFGHK", words: [("QJX", 7, 7)], playersTurn: false)
        var engine = try await launch()
        XCTAssertNil(engine.opponentsExchangeOrPass)
        try await wait(for: "the AI") { engine.isHumanTurn }
        XCTAssertEqual(SavedTile.count(on: try savedGame().board), 3)
        let shown = try XCTUnwrap(engine.opponentsExchangeOrPass)
        XCTAssertNotNil(shown.range(of: "^The AI (passed|exchanged (1 tile|[2-7] tiles))$", options: .regularExpression), shown)

        engine = try await launch()
        XCTAssertEqual(engine.opponentsExchangeOrPass, shown, "still there after a restart")
        engine.pass()
        XCTAssertNil(engine.opponentsExchangeOrPass)
    }

    /// The system can cancel a drag without saying so. The tile must not stay in the air.
    func testCancelledDrag() async throws {
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST")
        let engine = try await launch()
        engine.boardLayout = BoardLayout(frame: CGRect(x: 0, y: 100, width: 390, height: 403))
        let target = engine.boardLayout.center(row: 7, col: 7)

        engine.startDragFromRack(tile: engine.rack[0])
        engine.updateDragLocation(target)
        engine.cancelDrag()
        XCTAssertNil(engine.activeDragSource)
        engine.endDrag()
        XCTAssertTrue(engine.tentativePlacements.isEmpty)

        engine.startDragFromRack(tile: engine.rack[1])
        engine.updateDragLocation(target)
        engine.endDrag()
        XCTAssertEqual(engine.tentativePlacements, [TilePlacement(row: 7, col: 7, letter: "O", isBlank: false)])

        // Nor can a tile be dropped after the turn has ended.
        engine.startDragFromRack(tile: engine.rack[2])
        engine.pass()
        XCTAssertNil(engine.activeDragSource)
        try await wait(for: "the AI") { engine.isHumanTurn }
    }

    /// With VoiceOver a tile is picked up with one tap and put on a square with another.
    func testPlacingTilesWithoutDragging() async throws {
        try saveGame(rack: "HOUSEQ?", aiRack: "AEINRST")
        let engine = try await launch()
        let h = try XCTUnwrap(engine.rack.first { $0.letter == "H" })
        engine.activateSquare(row: 7, col: 7)
        XCTAssertTrue(engine.tentativePlacements.isEmpty, "nothing was picked up")
        engine.togglePickedUp(h)
        XCTAssertEqual(engine.pickedUpTileID, h.id)
        engine.togglePickedUp(h)
        XCTAssertNil(engine.pickedUpTileID, "put down again")

        engine.togglePickedUp(h)
        engine.activateSquare(row: 7, col: 7)
        XCTAssertEqual(engine.tentativePlacements, [TilePlacement(row: 7, col: 7, letter: "H", isBlank: false)])
        XCTAssertNil(engine.pickedUpTileID)
        XCTAssertEqual(engine.availableRack.count, 6)
        engine.activateSquare(row: 7, col: 7)
        XCTAssertTrue(engine.tentativePlacements.isEmpty, "taken back")
        XCTAssertEqual(engine.availableRack.count, 7)

        engine.togglePickedUp(try XCTUnwrap(engine.rack.first { $0.isBlank }))
        engine.activateSquare(row: 7, col: 8)
        XCTAssertEqual(engine.activeSheet, .blankPicker)
        engine.placeBlankAs(letter: "S")
        XCTAssertEqual(engine.tentativePlacements, [TilePlacement(row: 7, col: 8, letter: "S", isBlank: true)])

        // While tiles are chosen for an exchange, none can be placed.
        engine.togglePickedUp(h)
        engine.enterExchangeMode()
        engine.activateSquare(row: 7, col: 7)
        XCTAssertTrue(engine.tentativePlacements.isEmpty)
        XCTAssertNil(engine.pickedUpTileID)
        engine.cancelExchange()

        engine.togglePickedUp(h)
        engine.pass()
        XCTAssertNil(engine.pickedUpTileID)
        try await wait(for: "the AI") { engine.isHumanTurn }
    }

    // MARK: - Whole games against the AI

    func testGameWithARestartBeforeEveryMove() async throws {
        var engine = try await launch()
        XCTAssertTrue(engine.showModeSelection)
        engine.startNewGame()
        engine = try await finishGame(engine, restart: { _ in true })

        let game = try savedGame()
        checkEnd(of: game)
        try checkEveryMove()
        XCTAssertEqual(engine.players.map(\.score), game.players.map(\.score))
        XCTAssertNil(engine.unfinishedAIGame(), "a finished game is not offered on the start screen")
        XCTAssertEqual(archive.count, 1)
        let me = engine.localIndex
        XCTAssertEqual(archive.first?.localScore, game.players[me].score)
        XCTAssertEqual(archive.first?.opponentScore, game.players[1 - me].score)
        let result = try XCTUnwrap(archive.first).resultLabel
        XCTAssertEqual(engine.gameResultMessage, ["Won": "You won!", "Lost": "The AI won.", "Tie": "Tie game."][result])

        // The final board is still there after another restart, and is not recorded twice.
        engine = try await launch()
        XCTAssertTrue(engine.isGameOver)
        XCTAssertEqual(engine.players.map(\.score), game.players.map(\.score))
        XCTAssertEqual(archive.count, 1)
    }

    /// Restarting the app after the first move or two, and not again, used to spoil the end of
    /// about half of all games: tiles jumped from one rack to the other, and the bonus for the
    /// unplayed tiles was wrong. (See Game::addPosition in libquackle.)
    func testEndOfGamesRestartedEarly() async throws {
        for _ in 1...10 {
            var engine = try await launch()
            engine.startNewGame()
            defaults.savedGames = []
            engine = try await finishGame(engine, restart: { $0 == 1 || $0 == 2 })
            checkEnd(of: try savedGame())
            try checkEveryMove()
        }
        XCTAssertEqual(archive.count, 10)
    }

    func testSixthScorelessTurnIsAPass() async throws {
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", words: [("HI", 7, 7)], scores: [50, 40], scorelessTurns: 5)
        let engine = try await launch()
        engine.pass()
        XCTAssertTrue(engine.isGameOver)
        XCTAssertEqual(engine.players.map(\.score), [50 - 22, 40 - 7])
        checkEnd(of: try savedGame())
    }

    /// The tiles that count against the player are the ones just drawn, not the ones handed back.
    func testSixthScorelessTurnIsAnExchange() async throws {
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", words: [("HI", 7, 7)], scores: [50, 40], scorelessTurns: 5)
        let engine = try await launch()
        engine.exchangeTiles("HOUSEQV")
        XCTAssertTrue(engine.isGameOver)
        let game = try savedGame()
        XCTAssertEqual(game.players[0].score, 50 - points(game.players[0].rack))
        checkEnd(of: game)
    }

    func testBingoVocabulary() async throws {
        for (knowledge, tilesLaid) in [(0.0, 0...6), (1.0, 7...7)] {  // 0 if it exchanges
            for _ in 1...3 {
                defaults.set(knowledge, forKey: "aiBingoKnowledge")
                try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", words: [("HI", 7, 7)], playersTurn: false, skillLevel: 1)
                let engine = try await launch()
                try await wait(for: "the AI") { engine.isHumanTurn }
                let laid = SavedTile.count(on: try savedGame().board) - 2
                XCTAssertTrue(tilesLaid.contains(laid), "\(laid) tiles laid by an AI that knows \(knowledge) of the bingos")
            }
        }
    }

    /// Halfway, the AI knows a word with common letters, but not one with rare ones.
    func testBingoVocabularyAtHalf() async throws {
        for (aiRack, rack, knowsBingo) in [("AEINRST", "HOUSEQV", true), ("JUKEBOX", "AEINRST", false)] {
            for _ in 1...3 {
                defaults.set(0.5, forKey: "aiBingoKnowledge")
                try saveGame(rack: rack, aiRack: aiRack, playersTurn: false, skillLevel: 1)
                let engine = try await launch()
                try await wait(for: "the AI") { engine.isHumanTurn }
                XCTAssertEqual(SavedTile.count(on: try savedGame().board) == 7, knowsBingo,
                               "\(aiRack): \(engine.moveHistory.last?.moveDescription ?? "")")
            }
        }
    }

    func testAINeverMovesForThePlayer() async throws {
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", words: [("HI", 7, 7)])
        let engine = try await launch()
        XCTAssertNil(QuackleBridge.shared().haveComputerPlay(withBingoKnowledge: 1))
        engine.saveGameState()
        XCTAssertTrue(try savedGame().isHumanTurn)
        XCTAssertEqual(SavedTile.count(on: try savedGame().board), 2)
    }

    // MARK: - Saving

    /// While the AI's tiles fly to the board, the board on screen does not have them yet. A game
    /// saved at that moment used to be damaged, and was thrown away at the next launch.
    func testSaveWhileTheAITilesAreFlying() async throws {
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", words: [("HI", 7, 7)], skillLevel: 1)
        var engine = try await launch()
        engine.animatesMoves = true
        engine.pass()
        try await wait(for: "the AI's tiles") { engine.isAnimatingAIMove }
        let flying = engine.aiAnimTiles.count
        XCTAssertGreaterThan(flying, 0)
        XCTAssertEqual(engine.board.joined().filter { $0.letter != nil }.count, 2)

        engine.saveGameState()
        let data = savedData
        let game = try savedGame()
        XCTAssertTrue(game.isComplete)
        XCTAssertTrue(game.isHumanTurn)
        XCTAssertEqual(SavedTile.count(on: game.board), 2 + flying)
        XCTAssertEqual(game.moveHistory.map(\.playerIndex), [0, 1, 0, 1])

        try await wait(for: "the end of the animation") { !engine.isAnimatingAIMove }
        XCTAssertTrue(engine.isHumanTurn)
        defaults.set(data, forKey: "savedGameState")
        engine = try await launch()
        XCTAssertEqual(engine.board.joined().filter { $0.letter != nil }.count, 2 + flying)
        XCTAssertTrue(engine.isHumanTurn)
    }

    /// Old versions could save the played-through mark as a tile on the board.
    func testPlayedThroughMarkInAnOldSave() async throws {
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", words: [("HI", 7, 7)])
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(savedData)) as? [String: Any])
        var board = try XCTUnwrap(old["board"] as? [[Any]])
        board[7][9] = ["letter": ".", "isBlank": false]
        old["board"] = board
        defaults.set(try JSONSerialization.data(withJSONObject: old), forKey: "savedGameState")
        XCTAssertEqual(try savedGame().board[7][9]?.letter, ".")

        let engine = try await launch()
        XCTAssertFalse(engine.showModeSelection, "the game is opened")
        XCTAssertNil(engine.board[7][9].letter)
        engine.placeTile(letter: "S", isBlank: false, atRow: 7, col: 9)
        XCTAssertTrue(engine.isTentativeMoveValid, "the square is free for Quackle, too")
        XCTAssertEqual(engine.tentativeMoveScore, 6)
        engine.saveGameState()
        XCTAssertNil(try savedGame().board[7][9])
        XCTAssertTrue(try savedGame().isComplete)
    }

    /// The Mac app used to load everything again whenever its window was opened again.
    func testInitializingAgainDoesNothing() async throws {
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST")
        let engine = try await launch()
        engine.placeTile(letter: "H", isBlank: false, atRow: 7, col: 7)
        let rack = engine.rack.map(\.id)
        engine.initialize()
        try await pause(0.3)
        XCTAssertEqual(engine.tentativePlacements.count, 1)
        XCTAssertEqual(engine.rack.map(\.id), rack)
    }

    func testSettingsAreKeptApartFromTheGame() async throws {
        let first = QuackleEngine(defaults: defaults)
        first.skillLevel = 0.9
        first.bingoKnowledge = 0.4
        XCTAssertEqual(QuackleEngine(defaults: defaults).skillLevel, 0.9)
        XCTAssertEqual(QuackleEngine(defaults: defaults).bingoKnowledge, 0.4)

        // A game goes on as strong as it was started. The slider is for the next one.
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", skillLevel: 0.2)
        var engine = try await launch()
        XCTAssertEqual(engine.skillLevel, 0.9)
        XCTAssertEqual(engine.gameSkillLevel, 0.2)
        engine.saveGameState()
        XCTAssertEqual(try savedGame().skillLevel, 0.2)

        // After an update from a version that kept the settings in the saved game only.
        defaults.removeObject(forKey: "aiSkillLevel")
        engine = try await launch()
        XCTAssertEqual(engine.skillLevel, 0.2)

        // The same if that game is damaged. The settings in it are not.
        var damaged = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(savedData)) as? [String: Any])
        damaged["bag"] = [String]()
        defaults.set(try JSONSerialization.data(withJSONObject: damaged), forKey: "savedGameState")
        defaults.removeObject(forKey: "aiSkillLevel")
        engine = try await launch()
        XCTAssertTrue(engine.showModeSelection)
        XCTAssertNil(savedData)
        XCTAssertEqual(engine.skillLevel, 0.2)
    }

    // MARK: - Online games

    private func load(_ game: MultiplayerGameState, as player: Int, matchID: String = "m", in engine: QuackleEngine) {
        engine.loadMultiplayerState(game, localPlayerIndex: player, matchID: matchID)
    }

    func testOnlineGameFromTheDealToTheEnd() async throws {
        let engine = try await launch()
        var sent: [MultiplayerGameState] = []
        engine.onMultiplayerMoveCommitted = { [unowned engine] in
            if let game = engine.exportMultiplayerState() { sent.append(game) }
        }
        // Bob starts the game, and Ann moves first.
        engine.startMultiplayerGame(player1Name: "Ann", player2Name: "Bob", localPlayerIndex: 1,
                                    player1GameCenterID: "G:ann", player2GameCenterID: "G:bob", matchID: "m")
        XCTAssertFalse(engine.isLocalPlayerTurn)
        var game = try XCTUnwrap(engine.exportMultiplayerState())
        for _ in 1...80 where !game.isGameOver {
            // The game goes to the other player's device.
            let received = try JSONDecoder().decode(MultiplayerGameState.self, from: JSONEncoder().encode(game))
            let player = received.currentPlayerIndex
            load(received, as: player, in: engine)
            XCTAssertTrue(engine.isLocalPlayerTurn)
            XCTAssertEqual(engine.rack.map(\.letter).sorted(), received.playerRacks[player].sorted())
            XCTAssertEqual(engine.moveHistory.map(\.id), received.moveHistory.map(\.id))

            try await makeBestMove(in: engine)
            game = try XCTUnwrap(sent.popLast())
            XCTAssertEqual(sent.count, 0, "each move is sent once")
            XCTAssertTrue(QuackleEngine.isStructurallyValidMultiplayerState(game))
            XCTAssertEqual(game.relation(to: received), .newer)
            XCTAssertEqual(game.moveHistory[received.moveHistory.count].playerIndex, player)
            checkMove(from: Snapshot(received), to: Snapshot(game))
        }
        XCTAssertTrue(game.isGameOver)
        checkEnd(racks: game.playerRacks, scores: game.playerScores, bag: game.bag, moves: game.moveHistory)
        XCTAssertEqual(archive.map(\.id), ["m"])
        let me = engine.localPlayerIndex
        XCTAssertEqual(archive.first?.localName, ["Ann", "Bob"][me])
        XCTAssertEqual(archive.first?.localScore, game.playerScores[me])

        // The finished game as the other player gets it.
        load(game, as: 1 - me, in: engine)
        XCTAssertTrue(engine.isGameOver)
        XCTAssertEqual(engine.players.map(\.score), game.playerScores)
        engine.startDragFromRack(tile: TileModel(letter: "A", points: 1, isBlank: false))
        XCTAssertNil(engine.activeDragSource, "no moves on a finished board")
    }

    /// After a forfeit, the start screen is up but the bridge still has the online game. That
    /// one used to be saved over the AI game.
    func testLeavingAnOnlineGameKeepsTheAIGame() async throws {
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", words: [("HI", 7, 7)])
        let engine = try await launch()
        let before = savedData
        load(try onlineGame(racks: ["AEINRST", "BCDFGHI"]), as: 0, in: engine)
        engine.saveGameState()
        XCTAssertEqual(savedData, before)

        engine.leaveOnlineGame()
        XCTAssertTrue(engine.showModeSelection)
        engine.saveGameState()  // the app goes to the background
        XCTAssertEqual(savedData, before)

        XCTAssertNotNil(engine.unfinishedAIGame(), "the start screen offers to continue")
        engine.switchToAIGame()
        XCTAssertFalse(engine.showModeSelection)
        XCTAssertEqual(engine.gameMode, .ai)
        XCTAssertEqual(engine.rack.map(\.letter).sorted(), "HOUSEQV".map(String.init).sorted())
        XCTAssertEqual(engine.board[7][7].letter, "H")
    }

    /// The AI's answer can come after the player has gone to another game.
    func testAIMoveForAGameThatWasLeft() async throws {
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", words: [("HI", 7, 7)])
        let engine = try await launch()
        for delay in [0, 0.002, 0.01, 0.03] {
            engine.animatesMoves = true
            engine.pass()
            if delay > 0 { try await pause(delay) }
            load(try onlineGame(racks: ["AEINRST", "BCDFGHI"]), as: 0, in: engine)
            for _ in 1...8 {
                try await pause(0.05)
                XCTAssertFalse(engine.isAnimatingAIMove, "the AI's tiles fly to the wrong board")
            }
            XCTAssertEqual(engine.moveHistory.count, 2)
            XCTAssertEqual(engine.players.map(\.name), ["Ann", "Bob"])
            XCTAssertTrue(try savedGame().isComplete)
            engine.animatesMoves = false

            engine.switchToAIGame()
            try await wait(for: "the AI") { engine.isHumanTurn }
            XCTAssertEqual(engine.players.map(\.name), ["You", "AI"])
            XCTAssertEqual(engine.moveHistory.filter { $0.playerIndex == 0 }.count,
                           engine.moveHistory.filter { $0.playerIndex == 1 }.count)
            if engine.isGameOver { break }
        }
    }

    func testOpponentsMoveLeavesRackOrderAndZoomAlone() async throws {
        let engine = try await launch()
        var afterPass: MultiplayerGameState?
        engine.onMultiplayerMoveCommitted = { [unowned engine] in afterPass = engine.exportMultiplayerState() }
        let game = try onlineGame(racks: ["AEINRST", "BCDFGHI"])
        load(game, as: 0, in: engine)
        engine.pass()

        // On Bob's device.
        engine.showWaitingForOnlineGame()
        load(game, as: 1, in: engine)
        engine.moveRackTile(tileId: engine.rack[0].id, toVisualIndex: 6)
        engine.boardLayout = engine.boardLayout.zoomedIn(at: .center)
        let order = engine.rack.map(\.id)
        let next = try XCTUnwrap(afterPass)
        load(next, as: 1, in: engine)
        XCTAssertTrue(engine.isLocalPlayerTurn)
        XCTAssertEqual(engine.rack.map(\.id), order)
        XCTAssertTrue(engine.boardLayout.isZoomed)

        load(next, as: 1, matchID: "another", in: engine)
        XCTAssertFalse(engine.boardLayout.isZoomed)
    }

    func testOpponentsExchangeOrPassIsShown() async throws {
        let engine = try await launch()
        var sent: MultiplayerGameState?
        engine.onMultiplayerMoveCommitted = { [unowned engine] in sent = engine.exportMultiplayerState() }
        load(try onlineGame(racks: ["HOUSEQV", "AEINRST"], words: [("HI", 7, 7)]), as: 0, in: engine)
        XCTAssertNil(engine.opponentsExchangeOrPass)
        engine.exchangeTiles("QV")
        XCTAssertNil(engine.opponentsExchangeOrPass, "only the other player is told")

        // On Bob's device.
        load(try XCTUnwrap(sent), as: 1, in: engine)
        XCTAssertEqual(engine.opponentsExchangeOrPass, "They exchanged 2 tiles")
        engine.exchangeTiles("A")
        load(try XCTUnwrap(sent), as: 0, in: engine)
        XCTAssertEqual(engine.opponentsExchangeOrPass, "They exchanged 1 tile")
        engine.pass()
        XCTAssertNil(engine.opponentsExchangeOrPass)
        load(try XCTUnwrap(sent), as: 1, in: engine)
        XCTAssertEqual(engine.opponentsExchangeOrPass, "They passed")
        try place("8H (HI)S", in: engine)
        engine.commitTentativeMove()
        try await wait(for: "the move") { engine.moveHistory.count == 6 }
        load(try XCTUnwrap(sent), as: 0, in: engine)
        XCTAssertEqual(engine.board[7][9].letter, "S")
        XCTAssertTrue(engine.isLocalPlayerTurn)
        XCTAssertNil(engine.opponentsExchangeOrPass, "the board shows this move")
    }

    func testTryingOutAMoveDuringTheOpponentsTurn() async throws {
        let engine = try await launch()
        var sent = 0
        engine.onMultiplayerMoveCommitted = { sent += 1 }
        load(try onlineGame(racks: ["AEINRST", "HOUSEQV"]), as: 1, in: engine)
        engine.startDragFromRack(tile: engine.rack[0])
        XCTAssertNotNil(engine.activeDragSource)
        engine.cancelDrag()

        try place("8D HOUSE", in: engine)
        XCTAssertTrue(engine.isTentativeMoveValid)
        XCTAssertEqual(engine.tentativeMoveScore, 24)
        engine.commitTentativeMove()
        XCTAssertEqual(engine.message?.text, "It is not your turn")
        try await pause(0.05)
        XCTAssertEqual(sent, 0)
    }

    func testDamagedOnlineGameIsRefused() async throws {
        let engine = try await launch()
        let game = try onlineGame(racks: ["AEINRST", "HOUSEQV"], words: [("HI", 7, 7)])
        load(game, as: 0, in: engine)
        load(try withoutOneTile(game), as: 0, in: engine)
        XCTAssertEqual(engine.message?.text, "Failed to load game state")
        XCTAssertEqual(engine.board[7][8].letter, "I", "the game on screen stays")
        XCTAssertEqual(engine.exportMultiplayerState()?.bag.count, game.bag.count)
    }

    /// While an online game waits for its first position, the AI game is still in the bridge. It
    /// must not get the player's moves.
    func testNoMovesWhileWaitingForAnOnlineGame() async throws {
        try saveGame(rack: "HOUSEQV", aiRack: "AEINRST", words: [("HI", 7, 7)])
        let engine = try await launch()
        engine.showWaitingForOnlineGame()
        XCTAssertTrue(engine.isWaitingForOnlineGame)
        load(try withoutOneTile(onlineGame(racks: ["AEINRST", "BCDFGHI"])), as: 0, in: engine)
        XCTAssertTrue(engine.isWaitingForOnlineGame, "the position was refused")
        engine.messageWasRead()
        engine.pass()
        try await wait(for: "a message") { engine.message != nil }
        XCTAssertEqual(engine.message?.text, "It is not your turn")

        engine.switchToAIGame()
        XCTAssertFalse(engine.isWaitingForOnlineGame)
        XCTAssertTrue(engine.isHumanTurn)
        XCTAssertEqual(engine.moveHistory.count, 2)

        load(try onlineGame(racks: ["AEINRST", "BCDFGHI"]), as: 0, in: engine)
        XCTAssertFalse(engine.isWaitingForOnlineGame)
        XCTAssertTrue(engine.isLocalPlayerTurn)
    }

    private func withoutOneTile(_ game: MultiplayerGameState) throws -> MultiplayerGameState {
        var damaged = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(game)) as? [String: Any])
        damaged["bag"] = Array(game.bag.dropLast())
        return try JSONDecoder().decode(MultiplayerGameState.self, from: JSONSerialization.data(withJSONObject: damaged))
    }
}

/// Keeps every game that the engine saves, which it does after each move.
private final class RecordingDefaults: UserDefaults {
    var savedGames: [Data] = []

    override func set(_ value: Any?, forKey defaultName: String) {
        super.set(value, forKey: defaultName)
        if defaultName == "savedGameState", let data = value as? Data { savedGames.append(data) }
    }
}

/// The parts of a saved game or an online game that a move changes.
private struct Snapshot {
    let board: [[SavedTile?]]
    let racks: [[String]]
    let bag: [String]
    let moves: [MoveHistoryEntry]

    init(_ game: SavedGameState) {
        (board, racks, bag, moves) = (game.board, game.players.map(\.rack), game.bag, game.moveHistory)
    }

    init(_ game: MultiplayerGameState) {
        (board, racks, bag, moves) = (game.board, game.playerRacks, game.bag, game.moveHistory)
    }
}

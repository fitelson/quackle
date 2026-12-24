import Foundation

// Each scenario is one thing that has gone wrong before, or could. The devices "A" and "A2" belong
// to one player, "B" to the other, who is the "owner" (see FamilyMultiplayer).

struct Scenario {
    let name: String, about: String
    let body: @MainActor () async -> Void
}
@MainActor var scenarios: [Scenario] = []

@MainActor private func scenario(_ name: String, _ about: String, _ body: @escaping @MainActor () async -> Void) {
    scenarios.append(Scenario(name: name, about: about, body: body))
}

@MainActor func collectScenarios() {
    startingAGame()
    cancelling()
    sendingMoves()
    receivingMoves()
    endingAGame()
    forfeiting()
    besidesTheAIGame()
}

// MARK: - Helpers

/// A new device with the app open.
@MainActor func open(_ name: String) async -> SimulatedApp {
    let device = SimulatedDevice(name, playerID: name.hasPrefix("A") ? playerA : playerB)
    server.devices.append(device)
    server.synchronizeICloud()
    return await open(on: device)
}

/// Closes the app, if it is not closed yet, and opens it again.
@MainActor func reopen(_ app: SimulatedApp) async -> SimulatedApp {
    app.close()
    return await open(on: app.device)
}

@MainActor private func open(on device: SimulatedDevice) async -> SimulatedApp {
    let app = SimulatedApp(on: device)
    await app.open()
    await wait(4)
    return app
}

/// All are in the same running game and show the same moves, and one of the players is on turn.
@MainActor func areTogether(_ apps: SimulatedApp...) -> Bool {
    apps[0].matchID != nil && apps.allSatisfy { $0.matchID == apps[0].matchID && !$0.showsEnd && $0.moveIDs == apps[0].moveIDs }
        && Set(apps.filter(\.isOnTurn).map(\.device.playerID)).count == 1
}

/// `first` starts a game and `second` joins it. Then they make this many moves, `second` the first.
/// So after an even number it is the turn of `second`.
@MainActor private func startGame(_ first: SimulatedApp, _ second: SimulatedApp, moves: Int) async {
    first.tapPlayOnline()
    _ = await until(20) { first.matchID != nil }
    await wait(4)
    second.tapPlayOnline()
    _ = await until(30) { areTogether(first, second) }
    for i in 0..<moves {
        let mover = i % 2 == 0 ? second : first
        _ = await until(30) { mover.isOnTurn }
        await mover.playBestMove()
        await wait(2)
    }
    let isReady = await until(30) { areTogether(first, second) && (moves % 2 == 0 ? second : first).isOnTurn }
    if !isReady { check(false, "(preparation) there is a game after \(moves) moves") }
}

/// Both players make their best moves until the game is over.
@MainActor private func playToTheEnd(_ a: SimulatedApp, _ b: SimulatedApp) async {
    for _ in 0..<150 {
        guard await until(60, { a.isOnTurn || b.isOnTurn || (a.showsEnd && b.showsEnd) }) else { break }
        if a.showsEnd && b.showsEnd { break }
        await (a.isOnTurn ? a : b).playBestMove()
        await wait(0.3)
    }
    await wait(5)
    check(a.showsEnd && b.showsEnd && a.scores == b.scores, "the game can be played to the end: \(a.scores) and \(b.scores)")
    check(a.pastGames.count == 1 && b.pastGames.count == 1, "it is in Game History: \(a.pastGames), \(b.pastGames)")
}

/// `winner` makes the last move of the game. To get there quickly, nearly all tiles are put on the
/// board on Game Center, as if they had been played. `before` runs just before the move, and
/// `after` right after it.
@MainActor private func playLastMove(_ winner: SimulatedApp, against other: SimulatedApp, before: () -> Void = {},
                                     after: () async -> Void = { await wait(3) }) async {
    if !winner.isOnTurn {
        await other.playBestMove()
        _ = await until(30) { winner.isOnTurn }
    }
    let scores = fillBoard(of: server.match(winner.matchID!), for: winner.device.playerID)
    let hasArrived = await until(20) { winner.scores == scores && other.scores == scores }
    guard hasArrived, let last = winner.legalMoves().first(where: { $0.count == 1 }) else {
        return check(false, "(preparation) there is a last move")
    }
    before()
    await pause(0.03)
    winner.play(last)
    await after()
}

/// Puts nearly all tiles on the board. The player with this ID is ahead and keeps an E, which can
/// end the game: there is an AT with room for EAT and ATE. The other one keeps the V, which cannot.
/// Returns the scores, or nil if it is not possible.
@MainActor @discardableResult func fillBoard(of match: ServerMatch, for playerID: String) -> [Int]? {
    guard let game = match.game, !game.isGameOver else { return nil }
    var tiles = game.bag + game.playerRacks[0] + game.playerRacks[1], board = game.board
    for letter in ["E", "V", "A", "T"] {
        guard let index = tiles.firstIndex(of: letter) else { return nil }
        tiles.remove(at: index)
    }
    func room(_ row: Int, _ col: Int) -> [(row: Int, col: Int)] {
        (max(0, row - 1)...min(14, row + 1)).flatMap { r in (col - 2...col + 3).map { (r, $0) } }
    }
    let places = [14, 0, 13, 1, 12, 2, 11, 3].flatMap { row in [5, 8, 2, 11].map { (row: row, col: $0) } }
    guard let at = places.first(where: { room($0.row, $0.col).allSatisfy { board[$0.row][$0.col] == nil } }) else { return nil }
    board[at.row][at.col] = SavedTile(letter: "A", isBlank: false)
    board[at.row][at.col + 1] = SavedTile(letter: "T", isBlank: false)
    for square in 0..<225 where !tiles.isEmpty {
        let row = square / 15, col = square % 15
        if board[row][col] != nil || room(at.row, at.col).contains(where: { $0 == (row, col) }) { continue }
        let tile = tiles.removeLast()
        board[row][col] = SavedTile(letter: tile == "?" ? "E" : tile, isBlank: tile == "?")
    }
    let seat = game.player1GameCenterID == playerID ? 0 : 1
    var racks = [["V"], ["V"]], scores = [250, 250]
    racks[seat] = ["E"]
    scores[seat] = 300
    let filled = MultiplayerGameState(
        player1GameCenterID: game.player1GameCenterID, player2GameCenterID: game.player2GameCenterID,
        player1DisplayName: game.player1DisplayName, player2DisplayName: game.player2DisplayName,
        board: board, playerScores: scores, playerRacks: racks, bag: tiles,
        currentPlayerIndex: game.currentPlayerIndex, turnNumber: game.turnNumber, moveHistory: game.moveHistory,
        isGameOver: false, consecutiveScorelessTurns: 0)
    match.state.data = try! JSONEncoder().encode(filled)
    return scores
}

// MARK: - Starting a game

@MainActor private func startingAGame() {
    scenario("bothStartAtOnce", "Both tap Play Online at the same moment, and each opens a match.") {
        let a = await open("A"), b = await open("B")
        a.tapPlayOnline()
        b.tapPlayOnline()
        check(await until(200) { areTogether(a, b) }, "both end up in one game without another tap")
        await wait(1)
        check(server.matches.filter { !$0.isUnjoined }.map(\.state.seats) == [[playerB, playerA]], "it is the owner's")
        check(a.wasTold("There were two online games"), "the player who has moved to the other game is told")
        await playToTheEnd(a, b)
        check(!server.matches.contains(where: \.isGoingOn), "no match is left open")
    }

    scenario("ownerStarts", "The owner starts a game, and the other player joins a minute later.") {
        let b = await open("B"), a = await open("A")
        b.tapPlayOnline()
        await wait(60)
        a.tapPlayOnline()
        check(await until(6) { a.matchID == "M1" && a.isOnTurn }, "the player who joins moves first")
        await playToTheEnd(a, b)
    }

    scenario("opponentJoinsLater", "Nobody joins for minutes. The player closes the app, and then the other one joins.") {
        var a = await open("A")
        let b = await open("B")
        a.tapPlayOnline()
        await wait(200)
        check(a.matchID == "M1", "the player waits in the game they have started")
        a = await reopen(a)
        a.tapPlayOnline()
        check(await until(6) { a.matchID == "M1" }, "after opening the app again, too")
        a.close()
        b.tapPlayOnline()
        check(await until(6) { b.matchID == "M1" && b.isOnTurn }, "the other player joins it")
        await b.playBestMove()
        await wait(5)
        a = await reopen(a)
        a.tapPlayOnline()
        check(await until(6) { a.isOnTurn }, "then it is the first player's turn")
        await playToTheEnd(a, b)
    }

    scenario("dealNotSent", "The deal does not reach Game Center at first.") {
        let a = await open("A"), b = await open("B")
        await a.startAIGame()
        server.plan(.fails, .endTurn, for: a, times: .max)
        a.tapPlayOnline()
        await wait(12)
        check(a.hasUnsentMove && a.wasTold("The new game could not be sent yet"), "the player is told")
        a.tapAIGame()
        await wait(2)
        a.tapPlayOnline()
        await wait(4)
        check(a.device.keyValueStore.string(forKey: "activeMatchID") == nil, "the player's other devices do not hear of this match yet")
        server.endFaults()
        check(await until(20) { !a.hasUnsentMove }, "the deal is sent later without a tap")
        b.tapPlayOnline()
        check(await until(6) { areTogether(a, b) }, "and the other player can join")
    }

    scenario("firstLookFails", "Both start at once, and the first look for the other's match fails.") {
        let a = await open("A"), b = await open("B")
        a.tapPlayOnline()
        b.tapPlayOnline()
        _ = await until(4) { server.matches.filter(\.state.isOffered).count == 2 }
        server.plan(.fails, .find, for: a)
        check(await until(200) { areTogether(a, b) }, "a later look brings them together")
    }

    scenario("bothComeBackAtOnce", "Each has opened a match, gone to the AI game, and comes back at the same moment.") {
        let a = await open("A"), b = await open("B")
        a.tapPlayOnline()
        b.tapPlayOnline()
        _ = await until(4) { server.matches.filter(\.state.isOffered).count == 2 }
        a.tapAIGame()
        b.tapAIGame()
        await wait(400)
        a.tapPlayOnline()
        b.tapPlayOnline()
        check(await until(30) { areTogether(a, b) }, "they are in one game")
        await wait(300)
        check(areTogether(a, b), "and still are five minutes later")
    }

    for haveMoved in [false, true] {
        scenario(haveMoved ? "crossedAndMoved" : "crossed",
                 "Both look at the same moment, and each joins the other's match" + (haveMoved ? " and moves there." : ".")) {
            let a = await open("A"), b = await open("B")
            a.tapPlayOnline()
            b.tapPlayOnline()
            _ = await until(4) { server.matches.filter(\.state.isOffered).count == 2 }
            a.tapAIGame()
            b.tapAIGame()
            await wait(3)
            b.tapPlayOnline()
            await wait(294.5)  // the owner looks after five minutes
            server.holdsFinds = true
            a.tapPlayOnline()
            guard await until(40, { server.matches.filter { !$0.isUnjoined }.count == 2 }) else {
                return check(false, "(preparation) each has joined the other's match")
            }
            server.holdsFinds = false
            if haveMoved {
                _ = await until(3) { a.isOnTurn && b.isOnTurn }
                let first = await a.playBestMove()
                await wait(0.3)
                let second = await b.playBestMove()
                check(first && second, "(preparation) each has moved")
            }
            check(await until(30) { areTogether(a, b) }, "they end up in one game")
            await wait(6)
            check(areTogether(a, b), "and stay there")
            await playToTheEnd(a, b)
        }
    }

    scenario("startOnTwoDevices", "One player starts a game on two devices at once.") {
        let a = await open("A"), a2 = await open("A2"), b = await open("B")
        a.tapPlayOnline()
        a2.tapPlayOnline()
        await wait(10)
        b.tapPlayOnline()
        check(await until(30) { areTogether(a, a2, b) }, "all three devices end up in one game")
        await wait(5)
        check(server.matches.filter(\.isGoingOn).count == 1, "no other match is left open")
    }

    scenario("undealtMatches", "There are matches of ours that have never been dealt.") {
        server.matches = (1...3).map { ServerMatch("M\($0)", createdBy: playerA) }
        let a = await open("A"), b = await open("B")
        a.tapPlayOnline()
        check(await until(10) { a.matchID == "M4" }, "the player gets a new game")
        await wait(20)
        b.tapPlayOnline()
        check(await until(8) { areTogether(a, b) }, "which the other player can join")
        check(!server.matches.contains { $0.isUnjoined && $0.isGoingOn }, "the others are withdrawn")
    }

    scenario("fourGamesInARow", "Four games, each given up. The players start them in turn.") {
        let a = await open("A"), b = await open("B")
        for i in 1...4 {
            let first = i % 2 == 1 ? a : b, second = i % 2 == 1 ? b : a
            first.tapPlayOnline()
            await wait(140)
            second.tapPlayOnline()
            guard await until(30, { areTogether(a, b) }) else { return check(false, "game \(i) starts") }
            second.tapForfeit()
            await wait(12)
            a.tapNew()
            b.tapNew()
            await wait(3)
        }
        check(server.matches.allSatisfy { $0.state.status == .ended }, "no match is left open")
    }
}

// MARK: - Cancelling a game that has not begun

@MainActor private func cancelling() {
    scenario("cancelBeforeJoining", "A player cancels the game they have started, before the other one comes.") {
        let b = await open("B"), a = await open("A")
        b.tapPlayOnline()
        await wait(5)
        b.tapForfeit()
        await wait(5)
        check(b.screen == .start && b.pastGames.isEmpty, "the game is gone, and not in Game History")
        a.tapPlayOnline()
        check(await until(10) { a.matchID != nil && a.matchID != "M1" }, "the other player gets a new game")
        b.tapPlayOnline()
        check(await until(10) { areTogether(a, b) }, "which the first one can join")
        await playToTheEnd(a, b)
    }

    scenario("cancelWhileJoining", "A player cancels at the moment at which the other one joins.") {
        let b = await open("B"), a = await open("A")
        b.tapPlayOnline()
        await wait(8)
        b.tapForfeit()
        a.tapPlayOnline()
        await wait(20)
        check(a.matchID != "M1", "nobody is left in the cancelled game")
        a.tapPlayOnline()
        await wait(8)
        b.tapPlayOnline()
        check(await until(20) { areTogether(a, b) }, "they can start another one")
    }

    scenario("cancelAfterJoining", "A player cancels when the other one has joined, but nobody has moved.") {
        let b = await open("B"), a = await open("A")
        await startGame(b, a, moves: 0)
        b.tapForfeit()
        await wait(10)
        check(a.screen == .start && a.wasTold("cancelled the online game"), "the other player is told")
        check(a.pastGames.isEmpty && b.pastGames.isEmpty, "the game is not in Game History")
        check(server.matches[0].state.status == .ended, "it is closed on Game Center")
    }

    scenario("endingRefused", "Game Center refuses to end a match that nobody has joined.") {
        server.refusesToEndUnjoined = true
        let a = await open("A"), b = await open("B")
        a.tapPlayOnline()
        b.tapPlayOnline()
        check(await until(200) { areTogether(a, b) }, "both end up in one game all the same")
        await wait(5)
        check(server.matches.filter(\.isGoingOn).count == 1, "the player has quit the other match")
        await playToTheEnd(a, b)
        for app in [a, b] {
            app.tapNew()
            app.tapPlayOnline()
            await wait(10)
        }
        check(await until(20) { areTogether(a, b) }, "it does not get in the way of the next game")
    }
}

// MARK: - Sending a move

@MainActor private func sendingMoves() {
    scenario("replyLost", "A move arrives, but the app does not hear of it. It is closed, and the opponent answers.") {
        var a = await open("A")
        let b = await open("B")
        await startGame(a, b, moves: 3)
        server.plan(.replyLost, .endTurn, for: a)
        await a.playBestMove()
        _ = await until(5) { server.matches[0].game?.moveHistory.count == 4 }
        a.device.isOffline = true
        a.close()
        _ = await until(10) { b.isOnTurn }
        await b.playBestMove()
        await wait(5)
        a.device.isOffline = false
        a = await reopen(a)
        await wait(20)
        check(server.matches[0].game?.moveHistory.count == 5, "the opponent's answer is still there")
        check(!a.hasUnsentMove, "nothing is left to send")
        a.tapPlayOnline()
        check(await until(6) { areTogether(a, b) }, "both see the same game")
        await playToTheEnd(a, b)
    }

    scenario("moveOnTwoDevices", "A move made offline on one device, and another one on the player's second device.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 3)
        let a2 = await open("A2")
        a2.tapPlayOnline()
        check(await until(6) { areTogether(a, a2, b) }, "the second device opens the same game")
        a.device.isOffline = true
        await a.playBestMove()
        await wait(10)
        check(a.hasUnsentMove, "the first move is not sent")
        await a2.playBestMove()
        _ = await until(10) { b.isOnTurn }
        await b.playBestMove()
        await wait(3)
        a.device.isOffline = false
        check(await until(15) { areTogether(a, a2, b) }, "all three agree, with the move of the second device")
        check(await until(10) { a.wasTold("was not sent") && !a.hasUnsentMove }, "the player is told that the first move does not count")
        await playToTheEnd(a2, b)
        check(a.showsEnd, "the first device shows the end, too")
    }

    scenario("matchMissingOnce", "A match is missing from one answer, while there is an unsent move in it.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 3)
        a.device.isOffline = true
        await a.playBestMove()
        await wait(10)
        a.device.isOffline = false
        server.plan(.missing, .list, for: a)
        check(await until(15) { areTogether(a, b) && b.isOnTurn }, "the move arrives")
    }

    for hasUnsentMove in [false, true] {
        scenario(hasUnsentMove ? "matchGoneWithUnsentMove" : "matchGone",
                 "The match disappears from Game Center" + (hasUnsentMove ? " before a move has been sent." : ".")) {
            let a = await open("A"), b = await open("B")
            await startGame(a, b, moves: 3)
            if hasUnsentMove {
                a.device.isOffline = true
                await a.playBestMove()
            }
            server.matches.removeAll()
            a.device.isOffline = false
            await wait(25)
            check(a.screen == .start && a.wasTold("no longer on Game Center"), "the player is told, and is back at the start")
            a.tapPlayOnline()
            check(await until(10) { a.matchID != nil && !a.hasUnsentMove }, "a new game can be started")
        }
    }

    scenario("unsentMoveIsNotDropped", "\"Play Online\" with an unsent move, while Game Center gives bad answers.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 3)
        a.device.isOffline = true
        await a.playBestMove()
        let move = a.moveIDs.last!
        await wait(9)
        a.tapAIGame()
        await wait(2)
        a.device.isOffline = false
        server.plan(.missing, .list, for: a)
        server.plan(.fails, .load, for: a)
        a.tapPlayOnline()
        await wait(14)
        let hasArrived = server.matches[0].game!.moveHistory.contains { $0.id == move }
        check(hasArrived || a.hasUnsentMove, "the move has arrived or is still waiting")
        check(server.matches.count == 1, "no second game is started")
    }

    scenario("unsentMoveDuringAIGame", "A move cannot be sent. The player goes to the AI game, and the network comes back.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 3)
        a.device.isOffline = true
        await a.playBestMove()
        await wait(12)
        check(a.wasTold("the app will keep trying"), "the player is told")
        a.tapAIGame()
        await wait(2)
        a.device.isOffline = false
        check(await until(60) { !a.hasUnsentMove && b.isOnTurn }, "the move is sent during the AI game")
        check(a.showsAIGame, "and the player stays there")
    }
}

// MARK: - Receiving a move

@MainActor private func receivingMoves() {
    scenario("tilesStay", "The player tries out a move during the opponent's turn.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 3)
        await a.playBestMove()
        await wait(1)
        a.run {
            let tile = a.engine.rack.last { !$0.isBlank }!, isFree = { a.engine.board[$0 / 15][$0 % 15].letter == nil }
            let square = (0..<225).first(where: isFree)!
            a.engine.placeTile(letter: tile.letter, isBlank: false, atRow: square / 15, col: square % 15)
        }
        let rack = a.engine.rack.map(\.id)
        await wait(20)
        check(a.engine.tentativePlacements.count == 1 && a.engine.rack.map(\.id) == rack, "tile and rack stay as they are")
        server.rates.oldCopyInEvent = 1
        server.rates.oldCopyInList = 0.6
        await wait(25)
        check(a.engine.tentativePlacements.count == 1, "also when Game Center sends old copies")
        server.endFaults()
        await b.playBestMove()
        check(await until(10) { areTogether(a, b) && a.isOnTurn }, "the opponent's move arrives")
    }

    scenario("exchangeIsShown", "The opponent exchanges a tile, and later passes. The board does not show either.") {
        var a = await open("A")
        let b = await open("B")
        await startGame(a, b, moves: 2)
        check(b.engine.opponentsExchangeOrPass == nil, "there is nothing to say after a move with tiles")
        b.exchangeOneTile()
        check(await until(10) { a.isOnTurn }, "the exchange arrives")
        check(a.engine.opponentsExchangeOrPass == "They exchanged 1 tile", "the player is told how many tiles")
        check(b.engine.opponentsExchangeOrPass == nil, "the opponent is not")
        a = await reopen(a)
        let a2 = await open("A2")
        for app in [a, a2] {
            app.tapPlayOnline()
            check(await until(10) { app.engine.opponentsExchangeOrPass == "They exchanged 1 tile" },
                  "\(app.name) shows it after opening the app")
        }
        a.pass()
        check(await until(10) { b.isOnTurn && b.engine.opponentsExchangeOrPass == "They passed" }, "a pass is shown, too")
        await b.playBestMove()
        check(await until(10) { areTogether(a, a2, b) && a.isOnTurn }, "the opponent's move arrives")
        check(a.engine.opponentsExchangeOrPass == nil && a2.engine.opponentsExchangeOrPass == nil, "then it is gone")
    }

    scenario("oldCopiesForLong", "Game Center sends the game from before our move for 40 seconds.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 3)
        await a.playBestMove()
        await wait(1)
        let moves = a.moveIDs
        server.rates.oldCopyInList = 1
        server.rates.eventLost = 1
        await wait(40)
        check(a.moveIDs == moves, "our move stays on the board")
        server.endFaults()
        await wait(8)
        check(areTogether(a, b), "both agree in the end")
    }

    scenario("aiGameIsNotInterrupted", "An answer from Game Center arrives when the player has just gone to the AI game.") {
        let a = await open("A"), b = await open("B")
        await a.startAIGame()
        await startGame(a, b, moves: 2)
        a.run { a.gameCenter.pollForMatchUpdate() }
        await b.playBestMove()
        a.tapAIGame()
        await wait(12)
        check(a.showsAIGame, "the player stays there")
    }
}

// MARK: - The end of a game

@MainActor private func endingAGame() {
    for lastIsExchange in [false, true] {
        scenario(lastIsExchange ? "sixthTurnIsAnExchange" : "sixPasses",
                 "Six turns without a score" + (lastIsExchange ? ", the last of them an exchange." : ".")) {
            let a = await open("A"), b = await open("B")
            await startGame(a, b, moves: 2)
            let before = server.matches[0].game!.playerScores
            for i in 0..<6 {
                _ = await until(30) { a.isOnTurn != b.isOnTurn }
                let mover = a.isOnTurn ? a : b
                if i == 5 && lastIsExchange { mover.exchangeOneTile() } else { mover.pass() }
                await wait(5)
            }
            await wait(5)
            let end = server.matches[0].game!
            let expected = (0..<2).map { i in
                before[i] - end.playerRacks[i].reduce(0) { $0 + (TileModel.tilePoints[$1] ?? 0) }
            }
            check(end.isGameOver && server.matches[0].state.status == .ended, "the game is over")
            check(end.playerScores == expected, "each player loses the points left on their rack: \(end.playerScores), expected \(expected)")
            check(a.showsEnd && b.showsEnd && a.scores == expected && b.scores == expected, "both see that")
            for i in 0..<2 {
                check(a.engine.moveHistory.last { $0.playerIndex == i }?.totalScore == expected[i], "the move list ends with these scores")
            }
            a.tapNew()
            a.tapPlayOnline()
            await wait(8)
            b.tapNew()
            b.tapPlayOnline()
            check(await until(20) { areTogether(a, b) }, "the next game can be started")
        }
    }

    scenario("endWhileClosed", "The opponent makes the last move while the app is closed.") {
        var a = await open("A")
        let b = await open("B")
        await startGame(a, b, moves: 1)
        await playLastMove(b, against: a, before: { a.close() })
        a = await reopen(a)
        await wait(10)
        check(a.screen == .start && a.wasTold("is over"), "the player is told at the next launch")
        check(a.pastGames.count == 1, "the game is in Game History")
        check(a.gameCenter.playOnlineLabel == "Play Online", "there is nothing left to resume")
    }

    scenario("endDuringAIGame", "The opponent makes the last move while the player is in the AI game.") {
        let a = await open("A"), b = await open("B")
        await a.startAIGame()
        await startGame(a, b, moves: 1)
        await playLastMove(b, against: a, before: { a.tapAIGame() })
        await wait(10)
        check(a.showsAIGame && a.wasTold("is over"), "the player is told, and stays in the AI game")
        check(a.pastGames.count == 1, "the game is in Game History")
    }

    scenario("endNoticedOnResume", "The same, but no event arrives.") {
        let a = await open("A"), b = await open("B")
        await a.startAIGame()
        server.rates.eventLost = 1
        await startGame(a, b, moves: 1)
        await playLastMove(b, against: a, before: { a.tapAIGame() })
        a.tapPlayOnline()
        check(await until(10) { a.showsEnd && a.result == "You lost." }, "\"Resume Online Game\" shows the final board")
        check(a.pastGames.count == 1, "the game is in Game History")
        a.tapNew()
        a.tapPlayOnline()
        check(await until(10) { a.matchID == "M2" }, "the next tap starts a new game")
    }

    scenario("endOnTwoDevices", "The opponent makes the last move while the game is on both devices of a player.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 1)
        let a2 = await open("A2")
        a2.tapPlayOnline()
        check(await until(8) { areTogether(a, a2, b) }, "(preparation) the second device is in the game")
        await playLastMove(b, against: a)
        await wait(10)
        check(a.showsEnd && a2.showsEnd && a.result == "You lost." && a2.result == "You lost.", "both show the end")
        check(a.pastGames.count == 1 && a.pastGames == a2.pastGames, "the game is in Game History once")
    }

    scenario("endBeforeLastMove", "The news of the end arrives before the last move does.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 1)
        server.rates.eventLost = 1
        await playLastMove(b, against: a) {
            _ = await until(20) { server.matches[0].state.status == .ended }
            for request in [Request.list, .load, .loadData] { server.plan(.oldData, request, for: a, times: 2) }
            await wait(16)
        }
        check(a.showsEnd && a.result == "You lost." && a.scores == b.scores, "the player sees the last move and the result")
        check(a.pastGames.count == 1, "the game is in Game History")
    }

    scenario("endWithoutData", "The news of the end comes from an old copy of the match, without data.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 1)
        server.rates.eventLost = 1
        await playLastMove(b, against: a) {
            _ = await until(20) { server.matches[0].state.status == .ended }
            server.plan(.oldCopy, .list, for: a)
            server.plan(.noData, .list, for: a)
            await wait(12)
        }
        check(a.showsEnd && a.result == "You lost.", "the player sees the end and the result")
        check(a.gameCenter.playOnlineLabel == "Play Online", "there is nothing left to resume")
    }

    scenario("lastMoveOffline", "The last move is made offline, and the app stays open.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 1)
        await playLastMove(a, against: b, before: { a.device.isOffline = true })
        check(a.showsEnd && a.hasUnsentMove, "the game is over here, and the move is not sent")
        await wait(10)
        a.device.isOffline = false
        check(await until(20) { !a.hasUnsentMove && b.showsEnd }, "it is sent later, and the opponent sees the end")
        check(a.showsEnd && server.matches[0].state.status == .ended, "the final board stays, and the match is closed")
    }

    scenario("lastMoveOfflineThenNew", "The last move is made offline, and the player wants the next game at once.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 1)
        await playLastMove(a, against: b, before: { a.device.isOffline = true })
        a.tapNew()
        a.tapPlayOnline()
        await wait(12)
        check(a.wasTold("Game Center:") && server.matches.count == 1, "that is refused with a message")
        a.device.isOffline = false
        a.tapPlayOnline()
        check(await until(20) { a.matchID == "M2" }, "with a network, the player gets it")
        check(b.showsEnd && server.matches[0].state.status == .ended, "after the last move has been sent")
        check(a.pastGames.count == 1 && b.pastGames.count == 1, "the first game is in Game History")
    }

    for isClosed in [false, true] {
        scenario(isClosed ? "lastMoveReplyLostAndClosed" : "lastMoveReplyLost",
                 "The last move arrives, but the app does not hear of it" + (isClosed ? " and is closed." : ".")) {
            var a = await open("A")
            let b = await open("B")
            await startGame(a, b, moves: 1)
            await playLastMove(a, against: b, before: { server.plan(.replyLost, .endMatch, for: a) }) {
                _ = await until(20) { server.matches[0].state.status == .ended }
                if isClosed { a.close() }
            }
            if isClosed { a = await reopen(a) }
            await wait(14)
            check(!a.hasUnsentMove, "nothing is left to send")
            check(isClosed || (a.showsEnd && a.result == "You won!"), "the final board stays")
            check(b.showsEnd && b.result == "You lost.", "the opponent sees the end")
            check(a.pastGames.count == 1 && b.pastGames.count == 1, "the game is in Game History once")
            a.tapNew()
            a.tapPlayOnline()
            check(await until(10) { a.matchID == "M2" }, "the next game can be started")
        }
    }

    scenario("lastMoveUnsentElsewhere", "The last move was made on another device of the player and never sent from there.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 1)
        let a2 = await open("A2")
        await playLastMove(a, against: b, before: { a.device.isOffline = true })
        check(a.showsEnd && a.hasUnsentMove, "(preparation) the game is over on the first device only")
        a.close()
        a.device.isOffline = false
        await wait(6)  // iCloud passes Game History on
        a2.tapPlayOnline()
        check(await until(12) { a2.matchID == "M1" }, "the second device goes to this game, as it is still open")
        check(server.matches.count == 1, "and not to a new one")
        let again = await reopen(a)
        await wait(15)
        check(!again.hasUnsentMove && b.showsEnd, "when the first one is opened again, it sends the move")
    }

    scenario("lastMoveOnTwoDevices", "The game has just ended on one device, and the player makes another last move on the second.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 3)
        let a2 = await open("A2")
        a2.tapPlayOnline()
        _ = await until(8) { areTogether(a, a2, b) }
        await playLastMove(a, against: b, before: {
            SimulatedClock.speed = 2         // slow motion, to be quick enough
            server.rates.oldCopyInEvent = 1  // the news of the end comes without the last move
        }) {
            _ = await until(3) { server.matches[0].state.status == .ended }
            await pause(0.12)
            if let move = a2.legalMoves().last(where: { $0.count == 1 }) { a2.play(move) }
            await pause(4)
            SimulatedClock.speed = 20
            server.endFaults()
        }
        await wait(16)
        check(a2.showsEnd && a2.scores == server.matches[0].game?.playerScores, "the second device shows the real end")
        check(!a2.hasUnsentMove, "and has nothing to send")
    }
}

// MARK: - Giving up

@MainActor private func forfeiting() {
    for isOnTurn in [false, true] {
        scenario(isOnTurn ? "opponentForfeitsInTurn" : "opponentForfeits",
                 "The opponent forfeits while it is " + (isOnTurn ? "their" : "the other player's") + " turn.") {
            let a = await open("A"), b = await open("B")
            await startGame(a, b, moves: isOnTurn ? 4 : 3)
            b.tapForfeit()
            await wait(12)
            check(b.screen == .start && b.pastGames.first?.hasSuffix("Lost (forfeit)") == true, "the one who forfeits is at the start")
            check(a.showsEnd && a.result.contains("forfeited"), "the other one sees it on the final board: \(a.result)")
            check(a.pastGames.first?.hasSuffix("Won (forfeit)") == true, "and in Game History: \(a.pastGames)")
            check(server.matches[0].state.status == .ended, "the match is closed")
            a.tapNew()
            a.tapPlayOnline()
            check(await until(10) { a.matchID == "M2" }, "the next game can be started")
        }
    }

    scenario("forfeitTappedTwice", "The player taps Forfeit again, because nothing seems to happen.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 3)
        a.tapForfeit()
        check(a.gameCenter.isForfeiting, "the app shows that it is busy")
        await wait(0.3)
        a.tapForfeit()
        await wait(8)
        check(a.screen == .start && !a.gameCenter.isForfeiting && a.device.messages.isEmpty, "the player is at the start, without a message")
        check(a.pastGames.count == 1 && a.pastGames[0].hasSuffix("Lost (forfeit)"), "the game is in Game History once")
    }

    scenario("forfeitThenPlay", "The player forfeits and at once wants the next game.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 3)
        a.tapForfeit()
        await wait(0.1)
        a.tapAIGame()
        a.tapPlayOnline()
        check(await until(10) { a.matchID == "M2" }, "the player gets it")
        check(a.device.messages.isEmpty && a.pastGames.first?.hasSuffix("Lost (forfeit)") == true, "without a message, and the first one is in Game History")
    }

    scenario("forfeitOnOtherDevice", "The player forfeits on one device while the game is also on the other.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 3)
        let a2 = await open("A2")
        a2.tapPlayOnline()
        check(await until(8) { areTogether(a, a2, b) }, "(preparation) the second device is in the game")
        a.tapForfeit()
        check(await until(15) { a2.showsEnd && a2.result == "You forfeited." }, "the other device shows it")
    }

    scenario("bothForfeit", "Both forfeit at the same moment.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 3)
        a.tapForfeit()
        b.tapForfeit()
        await wait(16)
        check(a.pastGames.count == 1 && b.pastGames.count == 1, "the game is in Game History: \(a.pastGames), \(b.pastGames)")
        for app in [a, b] {
            app.tapNew()
            app.tapPlayOnline()
            await wait(6)
        }
        check(await until(200) { areTogether(a, b) }, "they can start the next game")
    }

    scenario("forfeitBeforeLastMoveArrives", "The last move is made offline, and the opponent forfeits before it arrives.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 3)
        await playLastMove(a, against: b, before: { a.device.isOffline = true })
        b.tapForfeit()
        await wait(8)
        a.device.isOffline = false
        await wait(16)
        check(!a.hasUnsentMove && server.matches[0].state.status == .ended, "the match is closed, with nothing left to send")
        check(a.pastGames.count == 1 && a.pastGames[0].hasSuffix("Won (forfeit)"), "the one who has made the move wins: \(a.pastGames)")
        check(b.pastGames.count == 1 && b.pastGames[0].hasSuffix("Lost (forfeit)"), "and the other one loses: \(b.pastGames)")
    }

    scenario("closingFails", "The opponent forfeits, and the app cannot close the match at first.") {
        var a = await open("A")
        let b = await open("B")
        await startGame(a, b, moves: 3)
        server.plan(.fails, .endMatch, for: a, times: .max)
        b.tapForfeit()
        await wait(12)
        check(a.showsEnd && a.result.contains("forfeited"), "the player sees that the opponent has forfeited")
        server.endFaults()
        a = await reopen(a)
        await wait(10)
        a.tapPlayOnline()
        check(await until(10) { a.matchID == "M2" }, "the next game can be started")
        check(server.matches[0].state.status == .ended, "the match is closed in the end")
    }

    scenario("opponentTimesOut", "Game Center puts the opponent out, because they have not moved for too long.") {
        let a = await open("A"), b = await open("B")
        await startGame(a, b, moves: 2)
        let match = server.matches[0]
        match.state.outcomes[match.seat(of: playerB)] = .timeExpired
        match.state.seatOnTurn = match.seat(of: playerA)
        await wait(14)
        check(a.showsEnd && a.result.contains("ran out of time"), "the player sees it: \(a.result)")
        check(a.pastGames.first?.hasSuffix("Won (forfeit)") == true, "and it is in Game History: \(a.pastGames)")
        check(b.pastGames.first?.hasSuffix("Lost (forfeit)") == true, "for the opponent, too: \(b.pastGames)")
        check(match.state.status == .ended, "the match is closed")
    }
}

// MARK: - The AI game beside the online game

@MainActor private func besidesTheAIGame() {
    scenario("forfeitKeepsAIGame", "The player forfeits the online game and goes back to the AI game.") {
        let a = await open("A"), b = await open("B")
        await a.startAIGame()
        for _ in 0..<3 {
            _ = await until(60) { a.isOnTurnInAIGame }
            await a.playBestMove()
            await wait(3)
        }
        _ = await until(60) { a.isOnTurnInAIGame }
        let moves = a.moveIDs
        await startGame(a, b, moves: 2)
        a.tapForfeit()
        await wait(6)
        a.goToBackground()
        check(a.savedAIGame?.moveHistory.map(\.id) == moves, "the saved AI game is as it was")
        a.tapAIGame()
        check(a.showsAIGame && a.moveIDs == moves, "and it goes on")
    }

    scenario("aiGameWithTrips", "An AI game, played to the end, with a trip to the online game after every third move.") {
        var a = await open("A")
        let b = await open("B")
        await a.startAIGame()
        checkSavedAIGame(on: a, isNew: true)
        var trips = 0, moves = 0
        while !a.engine.isGameOver && moves < 60 {
            guard await until(120, { a.showsAIGame && (a.isOnTurnInAIGame || a.engine.isGameOver) }), !a.engine.isGameOver else { break }
            await a.playBestMove()
            moves += 1
            guard moves % 3 == 0 else { continue }
            if trips % 2 == 0 { await wait(2) }  // otherwise the AI is still thinking
            a.tapPlayOnline()
            _ = await until(30) { a.matchID != nil }
            b.tapPlayOnline()
            _ = await until(30) { areTogether(a, b) }
            for _ in 0..<2 {
                await (a.isOnTurn ? a : b).playBestMove()
                await wait(4)
            }
            switch trips % 4 {
            case 1: a.goToBackground()
            case 2: a = await reopen(a)
            case 3: a.tapForfeit(); await wait(8); b.tapNew()
            default: break
            }
            if !a.showsAIGame { a.tapAIGame() }
            await wait(4)
            checkSavedAIGame(on: a)
            trips += 1
        }
        let aiGames = { a.history.games.filter { !$0.isOnline } }
        check(trips > 1 && a.showsAIGame && a.engine.isGameOver, "the AI game was played to the end, with \(trips) trips")
        check(aiGames().count == 1 && aiGames().first.map { Set([$0.localScore, $0.opponentScore]) } == Set(a.scores), "it is in Game History with the final scores")
        let result = a.result
        a = await reopen(a)
        check(a.showsAIGame && a.engine.isGameOver && a.result == result && aiGames().count == 1, "it is there again at the next launch, with its result")
    }
}

private extension SimulatedApp {
    var isOnTurnInAIGame: Bool { screen == .ai(isOver: false, isMyTurn: true) }
}

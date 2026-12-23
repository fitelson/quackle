import Foundation

// Random numbers with a seed. The devices run on real threads, so a seed does not give exactly
// the same run again. The log of a run is what helps.

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {  // SplitMix64
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
@MainActor var random = SeededGenerator(state: .random(in: 0 ... .max))
@MainActor func chance(_ probability: Double) -> Bool { Double.random(in: 0..<1, using: &random) < probability }

/// Two players on three devices play and tap at random, while Game Center makes mistakes and
/// devices go offline. Then everything works again, and after a while nothing may be lost and
/// everybody must agree.
@MainActor func randomGames(seed: UInt64) async {
    random = SeededGenerator(state: seed)
    SimulatedClock.speed = 60
    let isHard = seed % 3 == 0  // every third time, Game Center is much worse
    let rate = isHard ? 3.0 : 1.0
    server.rates = FaultRates(fails: 0.04 * rate, replyLost: 0.05 * rate, oldCopyInList: 0.05 * rate, oldCopyLoaded: 0.07 * rate,
                              oldCopyInEvent: 0.07 * rate, missingInList: 0.03 * rate, noData: 0.04 * rate, eventLost: 0.15 * rate)

    var apps: [SimulatedApp] = []
    for name in ["A", "A2", "B"] {
        let app = await open(name)
        await app.startAIGame()
        checkSavedAIGame(on: app, isNew: true)
        apps.append(app)
    }
    for _ in 0..<400 {
        let i = Int.random(in: 0..<3, using: &random)
        await doSomething(on: &apps[i])
        if chance(0.03), let match = server.matches.last(where: { $0.isGoingOn && !$0.isUnjoined }) {
            fillBoard(of: match, for: chance(0.5) ? playerA : playerB)
        }
        if chance(0.02) {  // everybody leaves the online game and comes back at the same moment
            for app in apps where app.matchID != nil && !app.showsEnd { app.tapAIGame() }
            await wait(4)
            for app in apps { app.tapPlayOnline() }
        }
        for app in apps {
            checkSavedAIGame(on: app)
            if app.matchID != nil, app.tilesInGame != 100 { check(false, "\(app.name) has \(app.tilesInGame) tiles") }
        }
        await wait(.random(in: 0.2...3, using: &random))
    }

    // Now everything works.
    server.endFaults()
    for app in apps { app.device.isOffline = false }
    await wait(45)
    let playing = apps.filter { $0.matchID != nil && !$0.showsEnd }
    if Set(playing.map(\.device.playerID)).count == 2, Set(playing.map(\.matchID)).count > 1 {
        log("The players look at different games. The owner looks for the other's after 15 minutes at the latest.")
        await wait(960)
        check(Set(playing.map(\.matchID)).count == 1, "both players have come to the same game without a tap")
    }

    // Everybody goes to the online game.
    for _ in 0..<10 {
        for app in apps where app.matchID == nil || app.showsEnd {
            if app.showsEnd { app.tapNew() }
            app.tapPlayOnline()
            await wait(8)
        }
        if await until(20, { areTogether(apps[0], apps[1], apps[2]) }) { break }
    }
    check(areTogether(apps[0], apps[1], apps[2]), "all devices are in one game and agree")
    for app in apps { check(!app.hasUnsentMove, "\(app.name) has nothing left to send") }
    if server.matches.contains(where: { $0.isUnjoined && $0.isGoingOn }) {
        // Game Center failed just when a match was to be withdrawn. That is made up for later.
        for app in apps {
            app.tapAIGame()
            await wait(4)
            app.tapPlayOnline()
            await wait(10)
        }
    }
    check(!server.matches.contains { $0.isUnjoined && $0.isGoingOn }, "no match is left open that nobody has joined")

    for move in madeMoves {
        let match = server.match(move.matchID)
        guard let game = match.game, !match.hasQuitter, !game.moveHistory.contains(where: { $0.id == move.entry.id }) else { continue }
        // Only another move in its place, made on the player's other device, can keep a move out.
        let hasOtherMove = game.moveHistory.contains { $0.turn == move.entry.turn && $0.playerIndex == move.entry.playerIndex }
        check(hasOtherMove, "\(move.app)'s move \(move.entry.moveDescription) in \(move.matchID) is not lost")
    }
    for app in apps { app.tapAIGame() }
    await wait(8)
    for app in apps {
        check(app.showsAIGame, "\(app.name) is back in the AI game")
        checkSavedAIGame(on: app)
    }
    checkGameHistory(of: apps)
    log("\(madeMoves.count) online moves in \(server.matches.count) matches, \(server.matches.filter { $0.state.status == .ended }.count) of them ended")
}

/// One random action of the player, and now and then something else that happens to a device.
@MainActor private func doSomething(on app: inout SimulatedApp) async {
    switch app.screen {
    case .loading:
        break
    case .start:
        if chance(0.7) {
            app.tapPlayOnline()
        } else if app.engine.unfinishedAIGame() != nil {
            app.tapAIGame()
        } else {
            app.run { app.engine.startNewGame() }
            checkSavedAIGame(on: app, isNew: true)
        }
    case .waitingForGame:
        if chance(0.05) { app.tapBackWhileWaiting() }
    case .online(_, isOver: true, _):
        if chance(0.4) { app.tapNew() }
    case .online(_, _, isMyTurn: true):
        await app.playSomeMove()
    case .online:
        if chance(0.01) { app.tapForfeit() } else if chance(0.05) { app.tapAIGame() }
    case .ai(let isOver, let isMyTurn):
        if isOver || chance(0.02) { app.tapNew() } else if chance(0.5) { app.tapPlayOnline() } else if isMyTurn { await app.playSomeMove() }
    }

    if app.device.isOffline ? chance(0.25) : chance(0.04) { app.device.isOffline.toggle() }
    if chance(0.03) {
        if chance(0.7) { app.goToBackground() }  // otherwise the app has crashed
        app = await reopen(app)
    } else if chance(0.05) {
        app.goToBackground()
        app.comeToFront()
    }
}

private extension SimulatedApp {
    /// All the tiles of the game on the screen, wherever they are.
    var tilesInGame: Int {
        engine.board.joined().filter { $0.letter != nil }.count + engine.rack.count + engine.opponentTileCount + engine.tilesInBag
    }
}

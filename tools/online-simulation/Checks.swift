import Foundation

// What must hold at any moment, whatever the players do and whatever goes wrong. These checks run
// by themselves in every scenario and in the random games. They only report what is wrong.

@MainActor private(set) var failures: [String] = []

@MainActor func check(_ holds: Bool, _ what: String) {
    log((holds ? "ok      " : "FAILED  ") + what)
    if !holds { failures.append(what) }
}

@MainActor private func report(_ problem: String) {
    if !failures.contains(problem) { check(false, problem) }
}

// MARK: - What a device sends

/// Called before Game Center replaces the game in a match with `data`.
@MainActor func checkWrite(_ data: Data, to match: ServerMatch, endsMatch: Bool) {
    let who = Current.launch.device.name, old = match.game
    guard let new = try? JSONDecoder().decode(MultiplayerGameState.self, from: data) else {
        if !data.isEmpty { report("\(who) sends data to \(match.id) that cannot be read") }
        if data.isEmpty, old != nil, !endsMatch { report("\(who) deletes the game in \(match.id)") }
        return
    }
    if !QuackleEngine.isStructurallyValidMultiplayerState(new) { report("\(who) sends an impossible position to \(match.id)") }
    if new.board.joined().contains(where: { $0?.letter == "." }) { report("\(who) sends the played-through mark as a tile to \(match.id)") }
    guard let old else { return }
    let before = old.moveHistory.map(\.id), after = new.moveHistory.map(\.id)
    if !after.starts(with: before) {
        report("\(who) erases moves in \(match.id): there were \(before.count), and now there are \(after.count)")
    }
    if before.isEmpty, after.isEmpty, old.playerRacks != new.playerRacks || old.bag != new.bag {
        report("\(who) deals \(match.id) a second time")
    }
    if before == after, !new.isGameOver, old.playerScores != new.playerScores {
        report("\(who) changes the scores in \(match.id) without a move")
    }
    if old.isGameOver { report("\(who) writes to \(match.id) after its last move") }
}

// MARK: - What a player is told

/// How the game in a match ended for the player with this ID, if it is over.
@MainActor private func result(of match: ServerMatch, for playerID: String) -> String? {
    guard let game = match.game, !match.isUnjoined else { return nil }
    let seat = match.seat(of: playerID)
    if match.state.outcomes[seat] == .quit { return "You forfeited." }
    if match.state.outcomes[1 - seat] == .quit { return "forfeited — you win!" }
    if match.state.outcomes[1 - seat] == .timeExpired { return "ran out of time — you win!" }
    if match.state.outcomes[seat] == .timeExpired { return "You ran out of time." }
    guard match.state.status == .ended, game.isGameOver else { return nil }
    let me = game.player1GameCenterID == playerID ? 0 : 1
    let mine = game.playerScores[me], theirs = game.playerScores[1 - me]
    return mine > theirs ? "You won!" : mine < theirs ? "You lost." : "Tie game."
}

/// Is a message true, as far as Game Center knows?
@MainActor func checkMessage(_ text: String, on app: SimulatedApp) {
    let me = app.device.playerID, matches = server.matches.filter { $0.state.seats.contains(me) }
    if text.contains("is over."), !matches.compactMap({ result(of: $0, for: me) }).contains(where: text.contains) {
        report("\(app.name) is told something that is true of no game: \(text)")
    }
    if text.contains("is in Game History"), !app.history.games.contains(where: \.isOnline) {
        report("\(app.name) is told to look into Game History, but there is no online game")
    }
    if text.contains("There were two online games") {
        let match = server.matches.first { $0.id == app.gameCenter.currentMatch?.matchID }
        if match?.isUnjoined != false { report("\(app.name) is told that both are in one game now, but they are not") }
    }
    if text.contains("cancelled the online game"),
       !matches.contains(where: { $0.state.outcomes[1 - $0.seat(of: me)] == .quit && ($0.game?.moveHistory.count ?? 0) < 2 }) {
        report("\(app.name) is told that the opponent has cancelled a game, but they have not")
    }
}

@MainActor private var wrongFinalBoards: [String: (problem: String, since: TimeInterval)] = [:]

/// Is the final board on the screen the right one, with the right result? For a few seconds it
/// may be wrong, until the news of the real end arrives. To be called again and again.
@MainActor func checkFinalBoard(of app: SimulatedApp) {
    guard let problem = problemWithFinalBoard(of: app) else { return wrongFinalBoards[app.name] = nil }
    guard let known = wrongFinalBoards[app.name], known.problem == problem else {
        return wrongFinalBoards[app.name] = (problem, SimulatedClock.now)
    }
    if SimulatedClock.now > known.since + 10 { report("For ten seconds, \(app.name) \(problem)") }
}

@MainActor private func problemWithFinalBoard(of app: SimulatedApp) -> String? {
    guard app.showsEnd, !app.hasUnsentMove, let match = server.matches.first(where: { $0.id == app.matchID }) else { return nil }
    guard let right = result(of: match, for: app.device.playerID) else {
        return "shows \(match.id) as over, but it is still open, and nothing is unsent"
    }
    if !app.result.contains(right) { return "shows \(match.id) with \"\(app.result)\" instead of \"\(right)\"" }
    if !match.hasQuitter, let game = match.game, game.isGameOver, app.scores != game.playerScores {
        return "shows \(match.id) with the scores \(app.scores) instead of \(game.playerScores)"
    }
    return nil
}

// MARK: - The AI game

@MainActor private var lastSavedAIGames: [String: SavedGameState] = [:]

/// The AI game saved on a device may only grow, move by move, whatever happens online. To be
/// called again and again; `isNew` if the player has just started another AI game.
@MainActor func checkSavedAIGame(on app: SimulatedApp, isNew: Bool = false) {
    let before = lastSavedAIGames[app.name], now = app.savedAIGame
    lastSavedAIGames[app.name] = now
    guard let before, !isNew else { return }
    guard let now else { return report("\(app.name): the saved AI game is gone") }
    if Set(now.players.map(\.name)) != ["You", "AI"] { report("\(app.name): an online game was saved as the AI game") }
    if !now.isComplete { report("\(app.name): the saved AI game does not have 100 tiles") }
    let movesBefore = before.moveHistory.map(\.id), movesNow = now.moveHistory.map(\.id)
    if !movesNow.starts(with: movesBefore) {
        report("\(app.name): the saved AI game had \(movesBefore.count) moves, and now has \(movesNow.count) others")
    }
    if movesNow == movesBefore,
       now.players.map(\.score) != before.players.map(\.score) || now.players.map(\.rack) != before.players.map(\.rack)
        || now.bag != before.bag || now.isHumanTurn != before.isHumanTurn {
        report("\(app.name): the saved AI game has changed without a move")
    }
}

// MARK: - Game History

/// Every finished game is in the Game History of both players once, with the right result and
/// score, and nothing else is.
@MainActor func checkGameHistory(of apps: [SimulatedApp]) {
    for app in apps {
        for match in server.matches where match.state.seats.contains(app.device.playerID) {
            let records = app.history.games.filter { $0.id == match.id }
            guard let game = match.game, game.moveHistory.count > 1,
                  let right = result(of: match, for: app.device.playerID) else {
                if !records.isEmpty { report("\(match.id) is in \(app.name)'s Game History, but it is not a finished game") }
                continue
            }
            guard records.count == 1, let record = records.first else {
                report("\(match.id) is in \(app.name)'s Game History \(records.count) times")
                continue
            }
            let label = right.contains("You forfeited") || right.contains("You ran out") ? "Lost (forfeit)"
                : right.contains("you win") ? "Won (forfeit)"
                : right == "You won!" ? "Won" : right == "You lost." ? "Lost" : "Tie"
            if record.resultLabel != label { report("\(match.id) is in \(app.name)'s Game History as \"\(record.resultLabel)\" instead of \"\(label)\"") }
            // If somebody forfeits just when a move arrives, that move may be missing in the record.
            let me = game.player1GameCenterID == app.device.playerID ? 0 : 1
            if !match.hasQuitter, [record.localScore, record.opponentScore] != [game.playerScores[me], game.playerScores[1 - me]] {
                report("\(match.id) is in \(app.name)'s Game History with the wrong score")
            }
        }
    }
}

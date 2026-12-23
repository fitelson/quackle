import Foundation
import GameKit
import Observation
#if os(iOS)
import UIKit
#endif

/// How a game came out for the local player.
private enum TerminalOutcome: Int, Codable {
    case won, lost, tied

    init(mine: Int, theirs: Int) {
        self = mine > theirs ? .won : mine < theirs ? .lost : .tied
    }

    /// As the player is told.
    var message: String {
        switch self {
        case .won: return "You won!"
        case .lost: return "You lost."
        case .tied: return "Tie game."
        }
    }

    /// As it is kept in Game History.
    var recorded: GameRecord.Result {
        switch self {
        case .won: return .won
        case .lost: return .lost
        case .tied: return .tied
        }
    }
}

private struct PendingTurn: Codable, Equatable {
    let matchID: String
    let data: Data
    /// nil = a normal mid-game turn (endTurn). Non-nil = a terminal end-match
    /// submission (endMatchInTurn) carrying the local player's outcome, so a
    /// transient failure can be retried instead of losing the game-deciding move.
    var terminal: TerminalOutcome?

    init(matchID: String, data: Data, terminal: TerminalOutcome? = nil) {
        self.matchID = matchID
        self.data = data
        self.terminal = terminal
    }

    /// The game with the unsent move in it.
    var state: MultiplayerGameState? {
        try? JSONDecoder().decode(MultiplayerGameState.self, from: data)
    }

    enum CodingKeys: String, CodingKey { case matchID, data, terminal }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        matchID = try c.decode(String.self, forKey: .matchID)
        data = try c.decode(Data.self, forKey: .data)
        terminal = try c.decodeIfPresent(TerminalOutcome.self, forKey: .terminal)
    }
}

private enum FamilyMultiplayer {
    static let fitelsonID = "A:_efcfe63bc31fd01cf29ea407c71d780a"
    static let szwarchID = "A:_ead7114711f507e29d1cf28ac791cfa7"
    static let allowedIDs: Set<String> = [fitelsonID, szwarchID]

    static func isAllowed(_ playerID: String) -> Bool {
        allowedIDs.contains(playerID)
    }

    static func opponentID(for localPlayerID: String) -> String? {
        switch localPlayerID {
        case fitelsonID: return szwarchID
        case szwarchID: return fitelsonID
        default: return nil
        }
    }

    /// EITHER account may create/initiate a game. The "owner" only matters if both open one
    /// at the same moment, so that each waits in a game of their own: then the other player
    /// leaves theirs and joins the owner's. Decided purely from the local ID (zero coordination).
    static let ownerID = allowedIDs.min() ?? fitelsonID
    static func isOwner(_ playerID: String) -> Bool { playerID == ownerID }

    /// When to look whether the opponent has opened a game too, in seconds after going to one
    /// that nobody has joined. The owner leaves it to the other player at first: if both looked
    /// at the same moment, they would just swap places. But the other player may have closed the
    /// app, or have an old version that does not look.
    ///
    /// Do not look more often than necessary. If the opponent has not opened a game, Game Center
    /// makes a new one, which then has to be withdrawn.
    static func waitsBeforeLooking(_ playerID: String) -> [TimeInterval] {
        isOwner(playerID) ? [300, 900] : [5, 30]
    }

    static func displayName(for playerID: String) -> String {
        switch playerID {
        case fitelsonID: return "fitelson"
        case szwarchID: return "Szwarch Of River Twilight"
        default: return "Opponent"
        }
    }
}

private enum FamilyMultiplayerError: LocalizedError {
    case unauthorizedAccount
    case unexpectedParticipants
    case notYourTurn
    case lastMoveNotSent
    case noMatchFound

    var errorDescription: String? {
        switch self {
        case .unauthorizedAccount:
            return "Online play is restricted to the two configured Game Center accounts."
        case .unexpectedParticipants:
            return "This online match has unexpected Game Center participants."
        case .notYourTurn:
            return "It is not your turn."
        case .lastMoveNotSent:
            return "The last move of your previous online game has not been sent yet. Check your internet connection and try again."
        case .noMatchFound:
            return "No match was found. Please try again."
        }
    }
}

@MainActor
@Observable
class GameCenterManager: NSObject, GKLocalPlayerListener {
    var isAuthenticated = false
    var localPlayerID = ""
    var localDisplayName = ""
    var authError: String?
    /// The online game to go back to, or the one on screen. Nil once it is over.
    var currentMatch: GKTurnBasedMatch?
    private(set) var isFinding = false
    private(set) var isForfeiting = false
    /// The player is about to leave the screen that is up, so nothing that the poll finds may
    /// change it any more.
    private var isLeaving: Bool { isFinding || isForfeiting }

    var canUseMultiplayer: Bool {
        isAuthenticated && FamilyMultiplayer.isAllowed(localPlayerID)
    }

    var playOnlineLabel: String {
        currentMatch == nil ? "Play Online" : "Resume Online Game"
    }

    /// False while the opponent has not joined the online game yet.
    var opponentHasJoined: Bool {
        currentMatch.map(isPaired) ?? true
    }

    /// True while a move has not reached Game Center.
    var hasUnsentMove: Bool { pendingTurn != nil }

    weak var engine: QuackleEngine?

    /// iCloud key-value store for sharing active match ID across devices
    private let kvStore = NSUbiquitousKeyValueStore.default
    private static let kActiveMatchID = "activeMatchID"

    /// The active match ID, synced across devices via iCloud KVS
    var sharedActiveMatchID: String? {
        get { kvStore.string(forKey: Self.kActiveMatchID) }
        set {
            guard newValue != sharedActiveMatchID else { return }
            if let newValue {
                kvStore.set(newValue, forKey: Self.kActiveMatchID)
            } else {
                kvStore.removeObject(forKey: Self.kActiveMatchID)
            }
            kvStore.synchronize()
            print("[GameCenter] Shared match ID → \(newValue ?? "nil")")
        }
    }

    // MARK: - Signing in

    private var hasSetAuthenticateHandler = false

    func authenticate() {
        guard !hasSetAuthenticateHandler else { return }
        hasSetAuthenticateHandler = true
        // Game Center calls this now, and again whenever the player's sign-in changes.
        GKLocalPlayer.local.authenticateHandler = { [weak self] viewController, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // GameKit needs to present its sign-in UI — present it instead of
                // silently dropping it (which left the user stuck on "Signing in…").
                if let viewController {
                    #if os(iOS)
                    let scene = UIApplication.shared.connectedScenes
                        .compactMap { $0 as? UIWindowScene }
                        .first { $0.activationState == .foregroundActive }
                    if let root = scene?.keyWindow?.rootViewController {
                        root.present(viewController, animated: true)
                    } else {
                        self.authError = "Sign in to Game Center in Settings to play online."
                        self.isAuthenticated = false
                    }
                    #else
                    self.authError = "Sign in to Game Center via System Settings to play online."
                    self.isAuthenticated = false
                    #endif
                    return
                }
                if let error {
                    self.authError = error.localizedDescription
                    self.isAuthenticated = false
                    return
                }
                let player = GKLocalPlayer.local
                self.isAuthenticated = player.isAuthenticated
                if player.isAuthenticated {
                    self.localPlayerID = player.gamePlayerID
                    self.localDisplayName = player.displayName
                    self.authError = self.canUseMultiplayer ? nil : FamilyMultiplayerError.unauthorizedAccount.localizedDescription
                    // Register only once, or every event would arrive twice.
                    player.unregisterListener(self)
                    player.register(self)
                    // (No friends-list usage: matchmaking is auto-match, not direct invite.)
                    // Restore any pending turn data from a previous failed submission
                    if self.pendingTurn == nil {
                        self.pendingTurn = self.loadPendingTurn()
                    }
                    if self.canUseMultiplayer {
                        self.loadActiveMatch()
                    }
                } else {
                    // Completed unauthenticated with no controller/error — don't
                    // leave the UI stuck on "Signing into Game Center…".
                    self.authError = "Not signed in to Game Center. Sign in to play online."
                }
            }
        }
    }

    // MARK: - What a match looks like

    private func isLocal(_ participant: GKTurnBasedParticipant) -> Bool {
        participant.player?.gamePlayerID == localPlayerID
    }

    private func isMyTurn(_ match: GKTurnBasedMatch) -> Bool {
        match.currentParticipant.map(isLocal) ?? false
    }

    /// Everyone but the local player. This INCLUDES an unresolved auto-match slot
    /// (player == nil), so that the first turn can be passed to an opponent who has not joined
    /// yet; isAllowedMatch guarantees no stranger is in the match.
    private func others(in match: GKTurnBasedMatch) -> [GKTurnBasedParticipant] {
        match.participants.filter { !isLocal($0) }
    }

    /// Whether both players are in the match. If not, it is one of our own that the opponent
    /// has not joined.
    private func isPaired(_ match: GKTurnBasedMatch) -> Bool {
        match.participants.count == 2 && match.participants.allSatisfy { $0.player != nil }
    }

    private func hasData(_ match: GKTurnBasedMatch) -> Bool {
        !(match.matchData ?? Data()).isEmpty
    }

    private func state(of match: GKTurnBasedMatch) -> MultiplayerGameState? {
        guard hasData(match), let data = match.matchData else { return nil }
        return try? JSONDecoder().decode(MultiplayerGameState.self, from: data)
    }

    /// Whether this player gave the game up, or was put out of it for not moving in time.
    private func hasLeft(_ participant: GKTurnBasedParticipant) -> Bool {
        participant.matchOutcome == .quit || participant.matchOutcome == .timeExpired
    }

    private func isLive(_ match: GKTurnBasedMatch) -> Bool {
        (match.status == .open || match.status == .matching) && !isOver(match)
    }

    /// Whether the match has ended or one of the players has left it. (In the second case it
    /// stays open on Game Center until the other player ends it.)
    private func isClosed(_ match: GKTurnBasedMatch) -> Bool {
        match.status == .ended || match.participants.contains(where: hasLeft)
    }

    /// Whether the game is over: the match is closed, or the last move has been made.
    private func isOver(_ match: GKTurnBasedMatch) -> Bool {
        isClosed(match) || state(of: match)?.isGameOver == true
    }

    private func lastTurnDate(_ match: GKTurnBasedMatch) -> Date {
        match.participants.compactMap(\.lastTurnDate).max() ?? match.creationDate
    }

    /// True if `match` is the online game the user is in, whether or not it is on screen.
    private func isActiveMatch(_ match: GKTurnBasedMatch) -> Bool {
        match.matchID == currentMatch?.matchID || match.matchID == sharedActiveMatchID
    }

    /// True if this online game is what the user is looking at. Nothing that comes in from Game
    /// Center may change the screen otherwise: the user may be playing the AI.
    private func isOnScreen(_ matchID: String) -> Bool {
        engine?.gameMode == .multiplayer && engine?.showModeSelection == false && currentMatch?.matchID == matchID
    }

    private func isAllowedMatch(_ match: GKTurnBasedMatch) -> Bool {
        let resolvedIDs = Set(match.participants.compactMap { $0.player?.gamePlayerID })
        guard resolvedIDs.isSubset(of: FamilyMultiplayer.allowedIDs) else {
            return false
        }

        if let state = state(of: match) {
            return isAllowedState(state, resolvedIDs: resolvedIDs)
        }

        if isPaired(match) {
            return resolvedIDs == FamilyMultiplayer.allowedIDs
        }

        return resolvedIDs.contains(localPlayerID)
    }

    private func isAllowedState(_ state: MultiplayerGameState, resolvedIDs: Set<String> = []) -> Bool {
        let stateIDs = Set([state.player1GameCenterID, state.player2GameCenterID].filter { !$0.isEmpty })
        let knownIDs = stateIDs.union(resolvedIDs)
        return knownIDs == FamilyMultiplayer.allowedIDs && knownIDs.contains(localPlayerID)
    }

    // MARK: - Loading matches

    /// Game Center may leave a match's data out until it is asked for. So ask, before taking a
    /// match for one that has not been dealt yet.
    private func loadData(of match: GKTurnBasedMatch) async throws {
        if hasData(match) { return }
        guard isPaired(match), !isClosed(match) else {
            // It may really have none, and then Game Center may call that an error.
            _ = try? await match.loadMatchData()
            return
        }
        for attempt in 0..<3 where !hasData(match) {
            if attempt > 0 { await pause(seconds: 1) }
            _ = try await match.loadMatchData()
        }
    }

    /// A match as it is on Game Center at this moment. The copy that load(withID:) returns can
    /// be an old one; loading the data brings all of it up to date.
    private func fetchMatch(_ matchID: String) async throws -> GKTurnBasedMatch {
        let match = try await GKTurnBasedMatch.load(withID: matchID)
        do {
            _ = try await match.loadMatchData()
        } catch {
            guard !isPaired(match) else { throw error }  // as in loadData(of:)
        }
        return match
    }

    /// Ask for a match by itself, because it is missing from the list. The list is not always
    /// complete. Nil only after three attempts: a single request can fail for other reasons.
    private func lookForMissing(_ matchID: String) async -> GKTurnBasedMatch? {
        for attempt in 1...3 {
            if attempt > 1 { await pause(seconds: 1) }
            if let match = try? await GKTurnBasedMatch.load(withID: matchID) { return match }
        }
        return nil
    }

    /// All matches between the two of us, with their data unless they are done with.
    private func loadAllMatches() async throws -> [GKTurnBasedMatch] {
        kvStore.synchronize()
        var matches = try await GKTurnBasedMatch.loadMatches()
        for id in Set([currentMatch?.matchID, sharedActiveMatchID, pendingTurn?.matchID].compactMap { $0 })
        where !matches.contains(where: { $0.matchID == id }) {
            if let match = await lookForMissing(id) { matches.append(match) }
        }
        matches = matches.filter(isAllowedMatch)
        for match in matches where !isDone(match) {
            try await loadData(of: match)
            print("[GameCenter]   match \(match.matchID): status=\(match.status.rawValue) paired=\(isPaired(match)) hasData=\(hasData(match)) over=\(isOver(match))")
        }
        return matches
    }

    /// Matches that ended while the app was running.
    private var endedMatchIDs: Set<String> = []

    /// Whether we know that this match is over, even if this copy of it does not say so. Game
    /// Center can send an old copy, and our own last move may still be on its way there.
    private func hasSeenEnd(of match: GKTurnBasedMatch) -> Bool {
        endedMatchIDs.contains(match.matchID) || engine?.historyStore?.contains(match.matchID) == true
    }

    /// Whether there is nothing left to do about this match. Finished games stay in Game Center's
    /// list, so there can be many of them.
    private func isDone(_ match: GKTurnBasedMatch) -> Bool {
        match.status == .ended && hasSeenEnd(of: match)
    }

    /// The online game to go back to, if there is one. A game with both players in it comes
    /// before one that the opponent has not joined. If there are several, take the one played
    /// last, or the first of those not joined: all devices, of both players, choose the same.
    private func bestLiveMatch(in matches: [GKTurnBasedMatch]) -> GKTurnBasedMatch? {
        let candidates = matches.filter {
            isAllowedMatch($0) && isLive($0) && (isPaired($0) || hasData($0)) && !hasSeenEnd(of: $0)
        }
        return candidates.min { a, b in
            if isPaired(a) != isPaired(b) { return isPaired(a) }
            if isPaired(a), lastTurnDate(a) != lastTurnDate(b) { return lastTurnDate(a) > lastTurnDate(b) }
            return a.matchID < b.matchID
        }
    }

    /// At launch, and whenever the player signs in: find the online game to go back to, and
    /// deal with games that ended while the app was not looking. Does not change the screen.
    func loadActiveMatch() {
        guard canUseMultiplayer else { return }
        Task {
            await waitForEngineInit()
            do {
                let matches = try await loadAllMatches()
                for match in matches where isOver(match) { await finish(match) }
                if currentMatch == nil, let match = bestLiveMatch(in: matches) {
                    print("[GameCenter] Found active match: \(match.matchID)")
                    currentMatch = match
                    sharedActiveMatchID = match.matchID
                }
            } catch {
                print("[GameCenter] loadActiveMatch error: \(error.localizedDescription)")
            }
            retryPendingTurn()
        }
    }

    // MARK: - Find or Create Match

    /// "Play Online": go to the online game, or start one.
    func findOrCreateMatch() {
        guard canUseMultiplayer else {
            engine?.showError(FamilyMultiplayerError.unauthorizedAccount.localizedDescription)
            return
        }
        guard !isFinding else { return }
        isFinding = true
        Task {
            defer { isFinding = false }
            // Let a forfeit finish first, and a poll: it may be looking for the opponent's match
            // itself.
            while isPolling || isForfeiting { await pause(seconds: 0.2) }
            do {
                try await goOnline()
            } catch {
                print("[GameCenter] Error: \(error.localizedDescription)")
                engine?.showError("Game Center: \(error.localizedDescription)")
            }
        }
    }

    private func goOnline() async throws {
        var matches = try await loadAllMatches()

        if let pending = pendingTurn {
            // A move that was made on this device has not been sent.
            let match = matches.first { $0.matchID == pending.matchID }
            if match == nil {
                print("[GameCenter] The unsent move belongs to a match that is gone; dropping it")
                drop(pending, because: "its game is no longer on Game Center")
            } else if pending.terminal != nil {
                // It ends its game. That has to be over before there can be another one.
                await sendPendingTurn(quietly: true)
                guard pendingTurn == nil else { throw FamilyMultiplayerError.lastMoveNotSent }
                matches = try await loadAllMatches()
            } else if let match, isLive(match) {
                try await open(match)
                return
            }
        }

        for match in matches where isOver(match) && !isActiveMatch(match) { await finish(match) }

        // The game we were in has ended, and the player has not been told: show how.
        if let ended = matches.first(where: { isOver($0) && isActiveMatch($0) }) {
            await finish(ended, show: true)
            return
        }

        // A game can be in Game History (which is in iCloud) and still be open on Game Center: if
        // its last move was made on another of our devices, and could not be sent from there. The
        // opponent is waiting for that move, so do not start another game.
        for match in matches where isPaired(match) && isLive(match) && hasSeenEnd(of: match) {
            // (Usually this is just an old copy of the match.)
            guard let match = try? await fetchMatch(match.matchID), isLive(match) else { continue }
            endedMatchIDs.remove(match.matchID)
            engine?.historyStore?.retract(match.matchID)
            try await open(match)
            engine?.showNotice("You have finished this game on another device, but your last move has not been sent from there. Open the app on that device, or make the move again here.")
            return
        }

        defer { withdrawFromUnjoined(matches) }
        if let live = bestLiveMatch(in: matches) {
            try await open(live)
        } else {
            try await open(try await findMatch())
        }
    }

    /// Ask Game Center for a match. It returns the one that the opponent has opened or, if there
    /// is none, a new one, which has no data yet.
    private func findMatch() async throws -> GKTurnBasedMatch {
        let request = GKMatchRequest()
        request.minPlayers = 2
        request.maxPlayers = 2
        for _ in 1...5 {
            let match = try await GKTurnBasedMatch.find(for: request)
            try await loadData(of: match)
            print("[GameCenter] find(for:) returned \(match.matchID) paired=\(isPaired(match)) hasData=\(hasData(match))")
            guard isAllowedMatch(match) else { throw FamilyMultiplayerError.unexpectedParticipants }
            guard isOver(match) else { return match }
            // The opponent opened this one, but cancelled it before we came. Try again.
            await end(match)
        }
        throw FamilyMultiplayerError.noMatchFound
    }

    /// The match that the opponent has opened and that we have not joined yet, if there is one.
    /// `own` is the match of our own that we are waiting in.
    private func opponentsMatch(besides own: GKTurnBasedMatch) async throws -> GKTurnBasedMatch? {
        let match = try await findMatch()
        if match.matchID == own.matchID { return nil }
        if isPaired(match) { return match }
        // The opponent has none open, so this is a new one of our own. We do not need another.
        do {
            try await withdraw(from: match)
        } catch {
            looksForOpponentsMatch = []  // or one more would be left behind each time
            throw error
        }
        return nil
    }

    /// There are two games between us, because one was started on two devices at the same moment.
    /// Leave `match`, and go on with `other`.
    private func moveOn(from match: GKTurnBasedMatch, to other: GKTurnBasedMatch) async throws {
        if isOnScreen(match.matchID) {
            try await open(other)
        } else {
            // The player has gone to the AI game meanwhile. Do not pull them back.
            currentMatch = other
            sharedActiveMatchID = other.matchID
        }
        engine?.showNotice("There were two online games between you and \(opponentName(in: other)). You are now both in the same one.")
        withdrawFromUnjoined([match])
    }

    /// Give up a match of our own that the opponent has not joined.
    private func withdraw(from match: GKTurnBasedMatch) async throws {
        print("[GameCenter] Withdrawing from unjoined match \(match.matchID)")
        if isMyTurn(match) {
            // We have not taken the first turn, so the opponent has not been offered this match.
            // Quitting would pass the turn on, and offer it. So end it instead.
            for p in match.participants { p.matchOutcome = .tied }
            do {
                try await match.endMatchInTurn(withMatch: match.matchData ?? Data())
            } catch {
                // Perhaps Game Center does not end a match with an empty seat. Then quit after
                // all: findMatch ends such a match if the opponent is given it.
                for p in match.participants { p.matchOutcome = .none }
                try await match.participantQuitInTurn(with: .quit, nextParticipants: others(in: match),
                                                      turnTimeout: GKTurnTimeoutNone, match: match.matchData ?? Data())
            }
        } else {
            try await match.participantQuitOutOfTurn(with: .quit)
        }
        try? await match.remove()
    }

    /// Of these matches, give up our own that the opponent has not joined, except for the one
    /// we are in: they are left over from a tap on another device, or from an old version.
    private func withdrawFromUnjoined(_ matches: [GKTurnBasedMatch]) {
        let extra = matches.filter { isLive($0) && !isPaired($0) && !isActiveMatch($0) && $0.matchID != pendingTurn?.matchID }
        guard !extra.isEmpty, currentMatch != nil else { return }
        Task {
            for match in extra {
                // It may have been joined since.
                guard let fresh = try? await fetchMatch(match.matchID), !isPaired(fresh), !isActiveMatch(fresh) else { continue }
                try? await withdraw(from: fresh)
            }
        }
    }

    // MARK: - Match Management

    /// Put a match on the screen: deal it if it is new, otherwise continue it.
    private func open(_ match: GKTurnBasedMatch) async throws {
        guard isAllowedMatch(match) else { throw FamilyMultiplayerError.unexpectedParticipants }
        print("[GameCenter] Opening \(match.matchID): isMyTurn=\(isMyTurn(match)) paired=\(isPaired(match)) hasData=\(hasData(match))")
        ensureMultiplayerCallback()
        behindSince = nil
        missedPolls = 0
        let waits = isPaired(match) ? [] : FamilyMultiplayer.waitsBeforeLooking(localPlayerID)
        looksForOpponentsMatch = waits.map { Date().addingTimeInterval($0) }

        if let pending = pendingTurn, pending.matchID == match.matchID, let state = pending.state {
            // Show our own copy, with the move that Game Center does not have yet.
            currentMatch = match
            load(state, from: match)
            lastLoadedData = pending.data
            retryPendingTurn()
        } else if let data = match.matchData, !data.isEmpty {
            let state = try JSONDecoder().decode(MultiplayerGameState.self, from: data)
            currentMatch = match
            load(state, from: match)
        } else if isMyTurn(match) {
            currentMatch = match
            deal(match)
        } else {
            currentMatch = match
            lastLoadedData = nil
            engine?.showWaitingForOnlineGame()
        }
    }

    /// Deal a new game, and give the opponent the first move.
    ///
    /// Game Center does not let anyone join a match until its first turn is over. If whoever
    /// starts the game also moved first, the opponent could not join while they were thinking,
    /// and would be given a match of their own. So the first turn is just the deal.
    private func deal(_ match: GKTurnBasedMatch) {
        guard let engine else { return }
        engine.startMultiplayerGame(
            player1Name: opponentName(in: match),
            player2Name: localDisplayName,
            localPlayerIndex: 1,
            player1GameCenterID: FamilyMultiplayer.opponentID(for: localPlayerID) ?? "",
            player2GameCenterID: localPlayerID,
            matchID: match.matchID
        )
        sendCommittedMove()
    }

    private func opponentName(in match: GKTurnBasedMatch) -> String {
        others(in: match).first?.player?.displayName
            ?? FamilyMultiplayer.displayName(for: FamilyMultiplayer.opponentID(for: localPlayerID) ?? "")
    }

    /// The game with the players' current names from Game Center, and which of the two is the
    /// local player. Nil if it is not a game between the two of us.
    private func resolve(_ state: MultiplayerGameState, in match: GKTurnBasedMatch) -> (state: MultiplayerGameState, localIndex: Int)? {
        guard isAllowedState(state, resolvedIDs: Set(match.participants.compactMap { $0.player?.gamePlayerID })) else {
            return nil
        }

        // Update display names and IDs from resolved match participants.
        // Two-pass so an empty stored player2 ID can't steal player1's participant:
        // pass 1 binds exact ID matches; pass 2 fills a still-empty player2 slot from
        // the single remaining unassigned participant.
        var s = state
        let resolved = match.participants.compactMap { $0.player }
        var usedIDs = Set<String>()
        // Pass 1: exact matches.
        for player in resolved {
            if player.gamePlayerID == s.player1GameCenterID {
                s.player1DisplayName = player.displayName
                usedIDs.insert(player.gamePlayerID)
            } else if !s.player2GameCenterID.isEmpty && player.gamePlayerID == s.player2GameCenterID {
                s.player2DisplayName = player.displayName
                usedIDs.insert(player.gamePlayerID)
            }
        }
        // Pass 2: fill an empty player2 from the one leftover participant.
        if s.player2GameCenterID.isEmpty {
            if let leftover = resolved.first(where: { !usedIDs.contains($0.gamePlayerID) && $0.gamePlayerID != s.player1GameCenterID }) {
                s.player2GameCenterID = leftover.gamePlayerID
                s.player2DisplayName = leftover.displayName
            }
        }

        if s.player1GameCenterID == localPlayerID { return (s, 0) }
        if s.player2GameCenterID == localPlayerID { return (s, 1) }
        return nil
    }

    /// Show an online game that is going on.
    private func load(_ state: MultiplayerGameState, from match: GKTurnBasedMatch) {
        guard let engine else { return }
        guard let (state, localIndex) = resolve(state, in: match) else {
            engine.showError(FamilyMultiplayerError.unexpectedParticipants.localizedDescription)
            return
        }
        engine.loadMultiplayerState(state, localPlayerIndex: localIndex, matchID: match.matchID)
        // Record what we just loaded so the poll doesn't reload identical data.
        lastLoadedData = match.matchData
        // All of this user's devices (same Apple ID) should open this match, so share its ID.
        // Never the ID of a match that has not been dealt: each device would then stay in its
        // own empty match, which was once a bug.
        if hasData(match) { sharedActiveMatchID = match.matchID }
    }

    /// Tracks last-loaded match data to avoid redundant reloads in poll
    private var lastLoadedData: Data?
    /// Since when Game Center has been sending a copy of the game that lacks the last move.
    private var behindSince: Date?

    /// Game Center has sent a copy of the game that is on screen. Show it if it has news.
    /// `asked`: we have asked for this match by itself.
    private func receive(_ match: GKTurnBasedMatch, asked: Bool = false) async {
        // The data may be newer than the rest of this copy, and have the last move in it.
        if isOver(match) { return await finish(match) }
        guard let engine, let data = match.matchData, !data.isEmpty else { return }
        if data == lastLoadedData {
            behindSince = nil
            return
        }
        guard let state = state(of: match) else {
            print("[GameCenter] Match data could not be decoded")
            return
        }
        // An answer that Game Center gave before our last move got there does not have that
        // move. Do not take the move back, unless Game Center goes on saying so, and also says
        // so when asked for this match by itself.
        if engine.multiplayerMatchID == match.matchID,
           let shown = engine.exportMultiplayerState(), state.relation(to: shown) == .older {
            let since = behindSince ?? Date()
            behindSince = since
            print("[GameCenter] This copy of the game is older than the one on screen")
            guard Date().timeIntervalSince(since) > 30 else { return }
            if !asked {
                guard let match = try? await fetchMatch(match.matchID), isOnScreen(match.matchID), !isLeaving else { return }
                return await receive(match, asked: true)
            }
        }
        print("[GameCenter] Match data changed (\(lastLoadedData?.count ?? 0) → \(data.count) bytes), loading it")
        behindSince = nil
        load(state, from: match)
    }

    // MARK: - Sending moves

    /// Pending turn data for retry if submission fails (persisted across app restarts)
    private var pendingTurn: PendingTurn? {
        didSet {
            if let pendingTurn, let data = try? JSONEncoder().encode(pendingTurn) {
                UserDefaults.standard.set(data, forKey: "pendingTurn")
            } else {
                UserDefaults.standard.removeObject(forKey: "pendingTurn")
            }
        }
    }

    private func loadPendingTurn() -> PendingTurn? {
        if let data = UserDefaults.standard.data(forKey: "pendingTurn"),
           let pendingTurn = try? JSONDecoder().decode(PendingTurn.self, from: data) {
            return pendingTurn
        }
        return nil
    }

    /// Ensures the multiplayer move callback is wired. Called every time we enter
    /// a multiplayer game, so the callback survives game-mode switches.
    private func ensureMultiplayerCallback() {
        engine?.onMultiplayerMoveCommitted = { [weak self] in self?.sendCommittedMove() }
    }

    /// The local player has moved (or dealt). Send the new position.
    private func sendCommittedMove() {
        guard let engine else { return }
        guard let state = engine.exportMultiplayerState(), let data = try? JSONEncoder().encode(state) else {
            engine.showError("Your move could not be sent.")
            return
        }
        var terminal: TerminalOutcome?
        if state.isGameOver {
            let outcome = TerminalOutcome(mine: state.playerScores[engine.localPlayerIndex],
                                          theirs: state.playerScores[1 - engine.localPlayerIndex])
            engine.gameResultMessage = outcome.message
            terminal = outcome
        }
        print("[Multiplayer] Sending \(data.count) bytes, gameOver=\(state.isGameOver)")
        // Save the move FIRST, so that it survives a failure or an app restart and is retried.
        // It goes to the match that the game on screen belongs to, whatever currentMatch is.
        pendingTurn = PendingTurn(matchID: engine.multiplayerMatchID, data: data, terminal: terminal)
        Task { await sendPendingTurn(quietly: false) }
    }

    /// Send a move that could not be sent before. Called at launch, when the app comes to the
    /// foreground, by the poll, and every now and then until it is sent.
    func retryPendingTurn() {
        Task { await sendPendingTurn(quietly: true) }
    }

    /// The submission that is going on, if any: there must never be two at the same time.
    private var sending: Task<Void, Never>?
    /// The next attempt after a failed one. The player may be in the AI game, with no poll.
    private var nextAttempt: Task<Void, Never>?

    /// Send the pending turn, or wait for a submission that is already going on. If it fails,
    /// `pendingTurn` stays. `quietly`: do not bother the player with the failure.
    private func sendPendingTurn(quietly: Bool) async {
        if let sending { return await sending.value }
        // Not signed in (perhaps for a moment only): keep the move for later.
        guard pendingTurn != nil, canUseMultiplayer else { return }
        let task = Task {
            var tried: PendingTurn?
            // Once more if there is a new one by now, of another game.
            while let pending = pendingTurn, pending != tried {
                await send(pending, quietly: quietly)
                tried = pending
            }
            sending = nil
            nextAttempt?.cancel()
            guard pendingTurn != nil else { return }
            nextAttempt = Task {
                await pause(seconds: 10)
                if !Task.isCancelled { retryPendingTurn() }
            }
        }
        sending = task
        await task.value
    }

    private func send(_ pending: PendingTurn, quietly: Bool) async {
        guard let ours = pending.state else {
            pendingTurn = nil
            return
        }
        var lastError: Error?
        for attempt in 1...3 {
            if attempt > 1 { await pause(seconds: Double(attempt - 1) * 2) }
            do {
                let match = try await fetchMatch(pending.matchID)
                // Dropped in the meantime, because the game has ended.
                guard pendingTurn == pending else { return }
                guard isAllowedMatch(match) else { throw FamilyMultiplayerError.unexpectedParticipants }

                // Game Center lets the player whose turn it is replace the whole game, so make
                // sure that ours has all the moves that are there. The move may also have
                // arrived earlier, even though we were told that it had failed.
                let relation = state(of: match).map { ours.relation(to: $0) } ?? .newer

                if pending.terminal == nil ? isOver(match) : isClosed(match) {
                    // Either our last move did arrive, or the game had ended before it: the
                    // opponent has given up, say, or it was finished on another of our devices.
                    print("[GameCenter] send: match is over")
                    if pending.terminal != nil, relation == .same { forget(pending.matchID) } else { await finish(match) }
                    if pendingTurn == pending { pendingTurn = nil }
                    return
                }

                if relation == .different {
                    print("[GameCenter] send: the game has gone on without this move; dropping it")
                    drop(pending, because: "the game had already gone on without it")
                    if isOnScreen(match.matchID) { await receive(match) }
                    return
                }
                let hasArrived = relation == .older || (relation == .same && pending.terminal == nil)
                if !hasArrived {
                    guard isMyTurn(match) else { throw FamilyMultiplayerError.notYourTurn }
                    if let terminal = pending.terminal {
                        applyOutcomes(terminal, to: match)
                        try await match.endMatchInTurn(withMatch: pending.data)
                    } else {
                        // No time limit: by default a player who does not move for a week is out.
                        try await match.endTurn(
                            withNextParticipants: others(in: match),
                            turnTimeout: GKTurnTimeoutNone,
                            match: pending.data
                        )
                    }
                }
                print("[GameCenter] send: SUCCESS (attempt \(attempt), hasArrived=\(hasArrived))")
                if pendingTurn == pending { pendingTurn = nil }
                if pending.terminal != nil {
                    forget(pending.matchID)
                    return
                }
                // The player may have gone on to another match meanwhile.
                if currentMatch == nil || currentMatch?.matchID == pending.matchID { sharedActiveMatchID = pending.matchID }
                if isOnScreen(pending.matchID) {
                    currentMatch = match
                    lastLoadedData = pending.data  // the poll need not load our own move
                    behindSince = nil
                    if hasArrived { await receive(match) }  // with the opponent's answer, perhaps
                }
                return
            } catch {
                lastError = error
                print("[GameCenter] send attempt \(attempt): FAILED — \(error.localizedDescription)")
            }
        }
        if !quietly {
            let what = ours.moveHistory.isEmpty ? "The new game" : "Your move"
            engine?.showError("\(what) could not be sent yet. It is saved, and the app will keep trying. (\(lastError?.localizedDescription ?? "Unknown error"))")
        }
    }

    /// Give up an unsent move, and tell the player.
    private func drop(_ pending: PendingTurn, because reason: String) {
        if pendingTurn == pending { pendingTurn = nil }
        // If it was the last move, the engine has put the game in Game History.
        if pending.terminal != nil { engine?.historyStore?.retract(pending.matchID) }
        // (If it was only the deal, nothing is lost.)
        guard pending.state?.moveHistory.isEmpty == false else { return }
        engine?.showNotice("Your last move on this device was not sent, because \(reason).")
    }

    private func applyOutcomes(_ terminal: TerminalOutcome, to match: GKTurnBasedMatch) {
        for p in match.participants where !hasLeft(p) {
            switch terminal {
            case .tied: p.matchOutcome = .tied
            case .won:  p.matchOutcome = isLocal(p) ? .won : .lost
            case .lost: p.matchOutcome = isLocal(p) ? .lost : .won
            }
        }
    }

    /// This match is over: it is no longer the one to go back to.
    private func forget(_ matchID: String) {
        endedMatchIDs.insert(matchID)
        if currentMatch?.matchID == matchID { currentMatch = nil }
        if sharedActiveMatchID == matchID { sharedActiveMatchID = nil }
        if pendingTurn?.matchID == matchID { pendingTurn = nil }
    }

    private func pause(seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Wait (briefly) for the engine's bridge init to complete before restoring a
    /// match, so an inbound turn event during the launch window can't race the
    /// staged C++ setup running on bridgeQueue. No-op once initialized.
    private func waitForEngineInit() async {
        var waited = 0
        while engine?.isInitialized != true && waited < 50 {
            await pause(seconds: 0.1)  // up to ~5s
            waited += 1
        }
    }

    // MARK: - Forfeit

    /// Give up the game on screen, or withdraw it if the opponent has not joined it.
    func forfeitMatch() {
        guard let engine, engine.loadedGame == .online, !isForfeiting else { return }
        let matchID = engine.multiplayerMatchID
        isForfeiting = true
        Task {
            defer { isForfeiting = false }
            do {
                let match = try await fetchMatch(matchID)
                guard isAllowedMatch(match) else { throw FamilyMultiplayerError.unexpectedParticipants }
                if isOver(match) {
                    // The opponent has given up first, or the game was forfeited on another device.
                    await finish(match)
                    return
                }
                if !isPaired(match) {
                    try await withdraw(from: match)
                } else {
                    if isMyTurn(match) {
                        try await match.participantQuitInTurn(
                            with: .quit,
                            nextParticipants: others(in: match),
                            turnTimeout: GKTurnTimeoutNone,
                            match: match.matchData ?? Data()
                        )
                    } else {
                        try await match.participantQuitOutOfTurn(with: .quit)
                    }
                    if wasPlayed(match) { archive(match, outcome: .lost, forfeited: true) }
                }
                print("[GameCenter] forfeit: SUCCESS")
                let wasOnScreen = isOnScreen(matchID)
                forget(matchID)
                if wasOnScreen { leaveMultiplayerToModeSelection(preserveMatch: false) }
            } catch {
                print("[GameCenter] forfeit FAILED: \(error.localizedDescription)")
                engine.showError("Failed to forfeit: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Polling

    private var isPolling = false
    /// Polls in a row whose answer did not include the match on screen.
    private var missedPolls = 0
    /// When to look whether the opponent has opened a game too (see waitsBeforeLooking).
    private var looksForOpponentsMatch: [Date] = []

    /// Ask Game Center for news of the game on screen. Called every 3 seconds.
    func pollForMatchUpdate() {
        guard let matchID = currentMatch?.matchID, !isPolling, !isLeaving else { return }
        isPolling = true
        Task {
            defer { isPolling = false }
            do {
                // Use loadMatches() instead of load(withID:) to avoid stale cached data
                let matches = try await GKTurnBasedMatch.loadMatches()
                // The player may have left this game while we were waiting for the answer.
                guard isOnScreen(matchID), !isLeaving else { return }
                try await update(matchID, from: matches)
            } catch {
                print("[GameCenter] poll error: \(error.localizedDescription)")
            }
        }
    }

    private func update(_ matchID: String, from matches: [GKTurnBasedMatch]) async throws {
        var found = matches.first { $0.matchID == matchID }
        if found == nil {
            // Perhaps the answer was incomplete. Only believe it after several in a row, and
            // after asking for this match by itself.
            missedPolls += 1
            print("[GameCenter] poll: match not found in loadMatches() (\(missedPolls) in a row)")
            guard missedPolls >= 3 else { return }
            found = await lookForMissing(matchID)
            guard isOnScreen(matchID), !isLeaving else { return }
        } else {
            missedPolls = 0
        }
        guard let match = found else {
            leaveMultiplayerToModeSelection(preserveMatch: false)
            engine?.showNotice("This online game is no longer on Game Center.")
            return
        }
        guard isAllowedMatch(match) else {
            print("[GameCenter] poll: match has unexpected participants — navigating away")
            leaveMultiplayerToModeSelection(preserveMatch: false)
            engine?.showError(FamilyMultiplayerError.unexpectedParticipants.localizedDescription)
            return
        }

        currentMatch = match
        if isOver(match) {
            await finish(match)
            return
        }

        // While our own move is still on its way, the copy on Game Center does not have it.
        // Loading that copy would take the move back, so send the move again instead.
        if pendingTurn?.matchID == matchID {
            print("[GameCenter] poll: move not sent yet — retrying instead of reloading")
            retryPendingTurn()
            return
        }

        // There is another game with both of us in it, and this one has no opponent in it or was
        // played less recently: go there. Otherwise each player might wait in a different game.
        // (Each has joined the other's, say, or this one was started on another of our devices.)
        if let other = bestLiveMatch(in: matches + [match]), other.matchID != matchID, isPaired(other) {
            print("[GameCenter] poll: moving on to \(other.matchID)")
            try await loadData(of: other)
            guard isOnScreen(matchID), !isLeaving else { return }
            try await moveOn(from: match, to: other)
            return
        }

        if !isPaired(match), let next = looksForOpponentsMatch.first, next <= Date() {
            looksForOpponentsMatch.removeFirst()
            await lookForOpponentsMatch(besides: match)
            return
        }

        try await loadData(of: match)
        guard isOnScreen(matchID), !isLeaving else { return }
        await receive(match)
    }

    /// We are waiting in a game of our own. If both players tapped Play Online at the same
    /// moment, the opponent is waiting in another one: then join that.
    private func lookForOpponentsMatch(besides own: GKTurnBasedMatch) async {
        print("[GameCenter] Nobody has joined yet — checking whether the opponent opened a game too")
        do {
            if let theirs = try await opponentsMatch(besides: own) { try await moveOn(from: own, to: theirs) }
        } catch {
            print("[GameCenter] could not check for the opponent's game: \(error.localizedDescription)")
        }
    }

    // MARK: - GKTurnBasedEventListener

    nonisolated func player(_ player: GKPlayer, receivedTurnEventFor match: GKTurnBasedMatch, didBecomeActive: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            print("[GameCenter] receivedTurnEvent: didBecomeActive=\(didBecomeActive), dataSize=\(match.matchData?.count ?? 0)")
            guard self.canUseMultiplayer, self.isAllowedMatch(match) else {
                print("[GameCenter] receivedTurnEvent: ignoring unexpected match \(match.matchID)")
                return
            }
            // Defer until the engine has finished bridge init — restoring over a
            // half-initialized C++ game can crash (null params before stage 1).
            await self.waitForEngineInit()
            guard self.engine?.isInitialized == true else {
                print("[GameCenter] receivedTurnEvent: engine still not initialized after wait — ignoring")
                return
            }
            if self.isOver(match) {
                await self.finish(match)
                return
            }
            // Only the online game on screen is updated. If the player is doing something else,
            // the news will be there when they come back to the game.
            guard self.isOnScreen(match.matchID) else {
                print("[GameCenter] receivedTurnEvent: \(match.matchID) is not on screen, ignoring event")
                return
            }
            self.currentMatch = match
            if self.pendingTurn?.matchID == match.matchID {
                self.retryPendingTurn()  // as in the poll
            } else {
                await self.receive(match)
            }
        }
    }

    nonisolated func player(_ player: GKPlayer, matchEnded match: GKTurnBasedMatch) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            print("[GameCenter] matchEnded callback, status=\(match.status.rawValue)")
            guard self.canUseMultiplayer, self.isAllowedMatch(match) else { return }
            await self.waitForEngineInit()
            guard self.engine?.isInitialized == true else {
                print("[GameCenter] matchEnded: engine still not initialized after wait — ignoring")
                return
            }
            await self.finish(match)
        }
    }

    // MARK: - Match End Handling

    /// Matches that `finish` is busy with: the poll and an event can report the same one.
    private var finishing: Set<String> = []

    /// Deal with a match that is over. It goes into Game History. If it is the online game the
    /// player was in, they are also told how it ended: on the final board if the game is on
    /// screen or has just been asked for (`show`), and with a message otherwise.
    private func finish(_ match: GKTurnBasedMatch, show: Bool = false) async {
        // If we have made a last move that came too late, the game has gone into Game History
        // with that as its end, which is wrong. (This is also necessary if `finish` is already
        // busy with this match: the move may have been made meanwhile.)
        let corrects = pendingTurn?.matchID == match.matchID && pendingTurn?.terminal != nil
        if corrects { engine?.historyStore?.retract(match.matchID) }

        guard let engine, finishing.insert(match.matchID).inserted else { return }
        defer { finishing.remove(match.matchID) }

        guard show || corrects || isActiveMatch(match) else {
            guard !isDone(match) else { return }
            try? await loadData(of: match)
            archive(match)
            await end(match)
            return
        }

        let match = await withLastMove(match)
        let wasOnScreen = isOnScreen(match.matchID)
        let result = result(of: match)
        print("[GameCenter] \(match.matchID) is over: \(result.message)")
        archive(match)
        forget(match.matchID)

        if show || wasOnScreen, result.wasPlayed, let state = state(of: match), let resolved = resolve(state, in: match) {
            // Show the final board and the result; user taps New to leave.
            var final = resolved.state
            final.isGameOver = true  // also if it was given up
            engine.loadMultiplayerState(final, localPlayerIndex: resolved.localIndex, matchID: match.matchID)
            engine.gameResultMessage = result.message
        } else {
            if wasOnScreen { leaveMultiplayerToModeSelection(preserveMatch: false) }
            engine.showNotice(result.wasPlayed
                ? "Your online game against \(opponentName(in: match)) is over. \(result.message) The final board is in Game History."
                : result.message)
        }

        await end(match)
    }

    /// The news that a match has ended can arrive before its last move does. If this copy has
    /// no last move, ask for the match again.
    private func withLastMove(_ match: GKTurnBasedMatch) async -> GKTurnBasedMatch {
        var match = match
        if !hasData(match) { _ = try? await match.loadMatchData() }
        for seconds in [1.0, 2, 3] {
            if match.participants.contains(where: hasLeft) || state(of: match)?.isGameOver == true { break }
            await pause(seconds: seconds)
            if let newer = try? await fetchMatch(match.matchID) { match = newer }
        }
        return match
    }

    /// If a match is still open on Game Center although it is over, because the opponent has left
    /// it, end it. Until then it would for ever be our turn there.
    private func end(_ match: GKTurnBasedMatch) async {
        guard match.status != .ended, isMyTurn(match) else { return }
        applyOutcomes(result(of: match).outcome ?? .tied, to: match)
        do {
            try await match.endMatchInTurn(withMatch: match.matchData ?? Data())
        } catch {
            print("[GameCenter] could not end \(match.matchID): \(error.localizedDescription)")
        }
    }

    /// How a match that is over came out, for the local player.
    private struct MatchResult {
        let message: String
        /// Nil if it is not known.
        let outcome: TerminalOutcome?
        var forfeited = false
        let wasPlayed: Bool
    }

    /// Whether each player has made a move. A game that is given up before that was only
    /// cancelled, and does not go into Game History.
    private func wasPlayed(_ match: GKTurnBasedMatch) -> Bool {
        isPaired(match) && (state(of: match)?.moveHistory.count ?? 0) > 1
    }

    private func result(of match: GKTurnBasedMatch) -> MatchResult {
        let state = state(of: match)
        let wasPlayed = wasPlayed(match)
        let local = match.participants.first(where: isLocal)
        let opponent = others(in: match).first

        if let local, hasLeft(local) {
            let message = !wasPlayed ? "You cancelled this online game."
                : local.matchOutcome == .quit ? "You forfeited." : "You ran out of time."
            return MatchResult(message: message, outcome: .lost, forfeited: true, wasPlayed: wasPlayed)
        }
        if let opponent, hasLeft(opponent) {
            let name = opponentName(in: match)
            let message = !wasPlayed ? "\(name) cancelled the online game."
                : opponent.matchOutcome == .quit ? "\(name) forfeited — you win!" : "\(name) ran out of time — you win!"
            return MatchResult(message: message, outcome: .won, forfeited: true, wasPlayed: wasPlayed)
        }

        // Played to the end: go by the scores. If the last move never arrived, take Game
        // Center's word for it.
        var outcome: TerminalOutcome?
        if let state, state.isGameOver, let resolved = resolve(state, in: match) {
            let scores = resolved.state.playerScores
            outcome = TerminalOutcome(mine: scores[resolved.localIndex], theirs: scores[1 - resolved.localIndex])
        } else {
            switch local?.matchOutcome {
            case .won: outcome = .won
            case .lost: outcome = .lost
            case .tied: outcome = .tied
            default: break
            }
        }
        return MatchResult(message: outcome?.message ?? "The game is over.", outcome: outcome, wasPlayed: wasPlayed)
    }

    /// Put a match that is over into Game History, unless it is there or was deleted from it.
    private func archive(_ match: GKTurnBasedMatch) {
        let result = result(of: match)
        guard result.wasPlayed else { return }
        archive(match, outcome: state(of: match)?.isGameOver == true ? nil : result.outcome, forfeited: result.forfeited)
    }

    /// `outcome`: nil if the scores decide it.
    private func archive(_ match: GKTurnBasedMatch, outcome: TerminalOutcome?, forfeited: Bool) {
        guard let store = engine?.historyStore, !store.contains(match.matchID),
              let state = state(of: match), let resolved = resolve(state, in: match) else { return }
        store.record(GameRecord(online: resolved.state, matchID: match.matchID, localIndex: resolved.localIndex,
                                date: lastTurnDate(match), outcome: outcome?.recorded, forfeited: forfeited))
        print("[GameCenter] Archived \(match.matchID)")
    }

    /// Exit a multiplayer game to mode selection in a coherent state. Crucially flips
    /// gameMode off .multiplayer so that nothing coming in from Game Center can
    /// re-hijack the UI back into the (cancelled/ended) game. Pass preserveMatch:true
    /// to keep currentMatch/KVS for a later resume (e.g. a deliberate Cancel).
    func leaveMultiplayerToModeSelection(preserveMatch: Bool) {
        if !preserveMatch {
            currentMatch = nil
            sharedActiveMatchID = nil
        }
        engine?.leaveOnlineGame()
    }
}

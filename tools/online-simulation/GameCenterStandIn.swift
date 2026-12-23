import AppKit

// A Game Center in memory. The classes have the names of GameKit's, so the app's code uses them
// as if they were the real ones. They behave as CLAUDE.md describes it under "What Game Center
// does". Where the real one behaves otherwise, the simulation proves nothing.

struct GameCenterError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

// MARK: - What can go wrong

enum Request { case list, load, loadData, find, endTurn, endMatch, quit, remove }

enum Fault {
    case fails      // an error, and nothing has happened
    case replyLost  // it has happened, but the device gets an error
    case missing    // the list is empty
    case oldCopy    // the match as it was one turn ago
    case oldData    // the match as it is now, but with the data of one turn ago
    case noData     // the match without its data
}

/// How often something goes wrong, from 0 (never) to 1 (always).
struct FaultRates {
    var fails = 0.0, replyLost = 0.0
    var oldCopyInList = 0.0, oldCopyLoaded = 0.0, oldCopyInEvent = 0.0
    var missingInList = 0.0, noData = 0.0, eventLost = 0.0
}

// MARK: - The server

@MainActor let server = GameCenterServer()

@MainActor final class GameCenterServer {
    var matches: [ServerMatch] = []
    var devices: [SimulatedDevice] = []
    var apps: [SimulatedApp] = []

    var rates = FaultRates()
    /// Answers nobody who looks for a match before both players have asked.
    var holdsFinds = false
    /// Refuses to end a match that nobody has joined.
    var refusesToEndUnjoined = false

    private var plannedFaults: [(fault: Fault, request: Request, device: String, times: Int)] = []
    private var finding: Set<String> = []

    /// The next requests of this kind from this device go wrong.
    func plan(_ fault: Fault, _ request: Request, for app: SimulatedApp, times: Int = 1) {
        plannedFaults.append((fault, request, app.name, times))
    }

    /// From now on, everything works.
    func endFaults() {
        plannedFaults = []
        rates = FaultRates()
    }

    func happens(_ rate: Double) -> Bool { rate > 0 && chance(rate) }

    /// What goes wrong with the request that is being made.
    func takeFaults(for request: Request) -> Set<Fault> {
        var faults: Set<Fault> = []
        for (i, planned) in plannedFaults.enumerated().reversed()
        where planned.request == request && planned.device == Current.launch.device.name {
            faults.insert(planned.fault)
            plannedFaults[i].times -= 1
            if plannedFaults[i].times == 0 { plannedFaults.remove(at: i) }
        }
        if happens(rates.fails) { faults.insert(.fails) }
        if happens(rates.replyLost) { faults.insert(.replyLost) }
        return faults
    }

    /// The way to Game Center and back. A device that is offline gets no further, and an app
    /// that has been closed never hears the answer.
    func travel(_ faults: Set<Fault> = []) async throws {
        let launch = Current.launch!
        await wait(.random(in: 0.08...0.4))
        if launch.isClosed { await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in } }
        if launch.device.isOffline { throw GameCenterError("The Internet connection appears to be offline.") }
        if faults.contains(.fails) { throw GameCenterError("The request failed.") }
    }

    func note(_ text: String) {
        log("\(Current.launch?.device.name ?? "-")  Game Center: \(text)")
    }

    func match(_ id: String) -> ServerMatch { matches.first { $0.id == id }! }

    /// A match that somebody else has opened, or a new one. Others are offered a match only
    /// after its creator has finished the first turn.
    func find(for playerID: String) async -> ServerMatch {
        if holdsFinds {
            finding.insert(playerID)
            _ = await until(60) { finding.count == 2 }
        }
        let offered = matches.filter {
            $0.isUnjoined && !$0.state.seats.contains(playerID) && $0.state.isOffered && $0.state.status != .ended
        }
        if let match = offered.randomElement(using: &random) {
            match.state.seats[1] = playerID
            match.state.status = .open
            note("joined \(match.id)")
            if holdsFinds { await wait(0.2) }  // the other one gets an answer, too
            return match
        }
        let match = ServerMatch("M\(matches.count + 1)", createdBy: playerID)
        matches.append(match)
        note("made \(match.id)")
        return match
    }

    /// Tells the other devices of both players.
    func sendEvent(about match: ServerMatch) {
        for launch in apps.map(\.launch) where !launch.isClosed && launch !== Current.launch
            && match.state.seats.contains(launch.device.playerID) && !happens(rates.eventLost) {
            let isOld = happens(rates.oldCopyInEvent)
            Current.$launch.withValue(launch) {
                _ = Task { @MainActor in
                    await wait(.random(in: 0.1...1))
                    guard !launch.isClosed, !launch.device.isOffline else { return }
                    let copy = match.copy(isOld ? [.oldCopy] : [])
                    for listener in launch.localPlayer.listeners {
                        if match.state.status == .ended {
                            listener.player(launch.localPlayer, matchEnded: copy)
                        } else {
                            listener.player(launch.localPlayer, receivedTurnEventFor: copy, didBecomeActive: false)
                        }
                    }
                }
            }
        }
    }

    func synchronizeICloud() {
        for player in [playerA, playerB] {
            NSUbiquitousKeyValueStore.synchronize(
                devices.filter { $0.playerID == player && !$0.isOffline }.map(\.keyValueStore))
        }
    }
}

/// A match as Game Center keeps it.
@MainActor final class ServerMatch {
    struct State {
        var seats: [String?]  // the IDs of the players; nil if nobody has joined yet
        var outcomes: [GKTurnBasedMatch.Outcome] = [.none, .none]
        var lastTurnDates: [Date?] = [nil, nil]
        var seatOnTurn = 0
        var data: Data?
        var status = GKTurnBasedMatch.Status.matching
        var isOffered = false
    }

    let id: String
    let creationDate = Date()
    var removedBy: Set<String> = []
    private var previousState: State
    var state: State { didSet { previousState = oldValue } }

    init(_ id: String, createdBy playerID: String) {
        self.id = id
        state = State(seats: [playerID, nil])
        previousState = state
    }

    var isUnjoined: Bool { state.seats.contains(nil) }
    var hasQuitter: Bool { state.outcomes.contains(.quit) }
    /// Neither ended nor given up.
    var isGoingOn: Bool { state.status != .ended && !hasQuitter && !state.outcomes.contains(.timeExpired) }

    /// The game in the match, or nil if it has not been dealt.
    var game: MultiplayerGameState? {
        state.data.flatMap { try? JSONDecoder().decode(MultiplayerGameState.self, from: $0) }
    }

    var summary: String {
        "\(id): \(state.status), joined: \(!isUnjoined), outcomes: \(state.outcomes.map { "\($0)" }), seat on turn: \(state.seatOnTurn), "
            + (game.map { "\($0.moveHistory.count) moves, scores: \($0.playerScores), over: \($0.isGameOver)" } ?? "not dealt")
    }

    func seat(of playerID: String) -> Int { state.seats.firstIndex(of: playerID)! }

    /// What a device gets to see of the match.
    func copy(_ faults: Set<Fault> = []) -> GKTurnBasedMatch {
        let copy = GKTurnBasedMatch(id, creationDate)
        fill(copy, faults)
        return copy
    }

    func fill(_ copy: GKTurnBasedMatch, _ faults: Set<Fault> = []) {
        let shown = faults.contains(.oldCopy) ? previousState : state
        copy.participants = (0..<2).map { seat in
            let participant = GKTurnBasedParticipant(shown.seats[seat].map { GKPlayer($0) })
            participant.matchOutcome = shown.outcomes[seat]
            participant.lastTurnDate = shown.lastTurnDates[seat]
            return participant
        }
        copy.currentParticipant = shown.status == .ended ? nil : copy.participants[shown.seatOnTurn]
        copy.status = shown.status
        copy.matchData = faults.contains(.noData) ? nil : faults.contains(.oldData) ? previousState.data : shown.data
    }
}

// MARK: - GameKit

let GKTurnTimeoutNone: TimeInterval = 0

final class GKMatchRequest {
    var minPlayers = 2
    var maxPlayers = 2
}

class GKPlayer {
    let gamePlayerID: String
    var displayName: String { gamePlayerID == playerA ? "Player A" : "Player B" }
    init(_ id: String) { gamePlayerID = id }
}

protocol GKLocalPlayerListener: AnyObject {
    func player(_ player: GKPlayer, receivedTurnEventFor match: GKTurnBasedMatch, didBecomeActive: Bool)
    func player(_ player: GKPlayer, matchEnded match: GKTurnBasedMatch)
}

final class GKLocalPlayer: GKPlayer, @unchecked Sendable {
    static var local: GKLocalPlayer { Current.launch.localPlayer }
    let isAuthenticated = true
    private(set) var listeners: [GKLocalPlayerListener] = []
    var authenticateHandler: ((NSViewController?, Error?) -> Void)? { didSet { authenticateHandler?(nil, nil) } }

    func register(_ listener: GKLocalPlayerListener) { listeners.append(listener) }
    func unregisterListener(_ listener: GKLocalPlayerListener) { listeners.removeAll { $0 === listener } }
}

@MainActor final class GKTurnBasedParticipant {
    enum Status { case unknown, invited, declined, matching, active, done }
    let player: GKPlayer?
    let status: Status
    var matchOutcome = GKTurnBasedMatch.Outcome.none
    var lastTurnDate: Date?

    init(_ player: GKPlayer?) {
        self.player = player
        status = player == nil ? .matching : .active
    }
}

@MainActor final class GKTurnBasedMatch {
    enum Outcome { case none, quit, won, lost, tied, timeExpired }
    enum Status: Int { case unknown, open, ended, matching }

    let matchID: String
    let creationDate: Date
    var participants: [GKTurnBasedParticipant] = []
    var currentParticipant: GKTurnBasedParticipant?
    var matchData: Data?
    var status = Status.open

    init(_ id: String, _ creationDate: Date) {
        matchID = id
        self.creationDate = creationDate
    }

    // MARK: Asking

    static func loadMatches() async throws -> [GKTurnBasedMatch] {
        let me = GKLocalPlayer.local.gamePlayerID, faults = server.takeFaults(for: .list), rates = server.rates
        // The list is made first and then travels, so it can be out of date when it arrives.
        let copies = server.matches
            .filter { $0.state.seats.contains(me) && !$0.removedBy.contains(me) }
            .filter { _ in !faults.contains(.missing) && !server.happens(rates.missingInList) }
            .map { match in
                var ofThisOne = faults
                if server.happens(rates.oldCopyInList) { ofThisOne.insert(.oldCopy) }
                if server.happens(rates.noData) { ofThisOne.insert(.noData) }
                return match.copy(ofThisOne)
            }
            .filter { copy in copy.participants.contains { $0.player?.gamePlayerID == me } }
        try await server.travel(faults)
        return copies
    }

    static func load(withID id: String) async throws -> GKTurnBasedMatch {
        var faults = server.takeFaults(for: .load)
        try await server.travel(faults)
        guard let match = server.matches.first(where: { $0.id == id }) else {
            throw GameCenterError("There is no such match.")
        }
        if server.happens(server.rates.oldCopyLoaded) { faults.insert(.oldCopy) }
        if server.happens(server.rates.noData) { faults.insert(.noData) }
        let copy = match.copy(faults), me = GKLocalPlayer.local.gamePlayerID
        return copy.participants.contains { $0.player?.gamePlayerID == me } ? copy : match.copy()
    }

    @discardableResult func loadMatchData() async throws -> Data? {
        let faults = server.takeFaults(for: .loadData)
        try await server.travel(faults)
        server.match(matchID).fill(self, faults)
        return matchData
    }

    static func find(for request: GKMatchRequest) async throws -> GKTurnBasedMatch {
        try await server.travel(server.takeFaults(for: .find))
        return await server.find(for: GKLocalPlayer.local.gamePlayerID).copy()
    }

    // MARK: Changing

    func endTurn(withNextParticipants next: [GKTurnBasedParticipant], turnTimeout: TimeInterval,
                 match data: Data) async throws {
        try await change(.endTurn, "turn ended in \(matchID)", data: data, inTurn: true) { state, seat in
            state.isOffered = true
            state.lastTurnDates[seat] = Date()
            state.seatOnTurn = 1 - seat
        }
    }

    func endMatchInTurn(withMatch data: Data) async throws {
        let outcomes = participants.map(\.matchOutcome)
        guard !outcomes.contains(.none) else { throw GameCenterError("An outcome is missing.") }
        try await change(.endMatch, "\(matchID) ended", data: data, inTurn: true) { state, seat in
            state.lastTurnDates[seat] = Date()
            state.outcomes = zip(state.outcomes, outcomes).map { $0 == .quit ? .quit : $1 }
            state.status = .ended
        }
    }

    func participantQuitInTurn(with outcome: Outcome, nextParticipants: [GKTurnBasedParticipant],
                               turnTimeout: TimeInterval, match data: Data) async throws {
        try await change(.quit, "player quit \(matchID) in turn", data: data, inTurn: true) { state, seat in
            state.outcomes[seat] = outcome
            state.isOffered = true
            state.lastTurnDates[seat] = Date()
            state.seatOnTurn = 1 - seat
        }
    }

    func participantQuitOutOfTurn(with outcome: Outcome) async throws {
        try await change(.quit, "player quit \(matchID) out of turn", data: nil, inTurn: false) { state, seat in
            state.outcomes[seat] = outcome
        }
    }

    func remove() async throws {
        try await server.travel(server.takeFaults(for: .remove))
        let match = server.match(matchID), me = GKLocalPlayer.local.gamePlayerID
        guard match.state.status == .ended || match.state.outcomes[match.seat(of: me)] != .none else {
            throw GameCenterError("The match is still open.")
        }
        match.removedBy.insert(me)
        server.note("\(matchID) removed from the list")
    }

    private func change(_ request: Request, _ note: String, data: Data?, inTurn: Bool,
                        _ body: (inout ServerMatch.State, Int) -> Void) async throws {
        let faults = server.takeFaults(for: request)
        try await server.travel(faults)
        let match = server.match(matchID), seat = match.seat(of: GKLocalPlayer.local.gamePlayerID)
        guard match.state.status != .ended else { throw GameCenterError("The match is no longer open.") }
        guard (match.state.seatOnTurn == seat) == inTurn else { throw GameCenterError("It is the wrong player's turn.") }
        guard match.state.outcomes[seat] == .none else { throw GameCenterError("This player has already quit.") }
        if request == .endMatch, server.refusesToEndUnjoined, match.isUnjoined {
            throw GameCenterError("The match cannot be ended before somebody has joined.")
        }
        var state = match.state
        if let data {
            checkWrite(data, to: match, endsMatch: request == .endMatch)
            state.data = data
        }
        body(&state, seat)
        match.state = state
        server.note(note)
        server.sendEvent(about: match)
        if faults.contains(.replyLost) {
            server.note("(the reply is lost)")
            throw GameCenterError("The network connection was lost.")
        }
    }
}

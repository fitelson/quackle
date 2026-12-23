import Foundation
import Observation

struct TilePlacement: Equatable {
    let row: Int
    let col: Int
    let letter: String
    let isBlank: Bool
}

struct AIAnimTile: Identifiable {
    let id = UUID()
    let letter: String
    let isBlank: Bool
    let points: Int
    let targetRow: Int
    let targetCol: Int
    let rackIndex: Int  // which opponent rack slot this tile comes from
}

struct MoveHistoryEntry: Identifiable, Codable {
    let id: UUID
    let turn: Int
    /// Player index (0 or 1) the move belongs to. -1 for legacy entries decoded
    /// from data written before this field existed.
    let playerIndex: Int
    let playerName: String
    let moveDescription: String
    let score: Int
    let totalScore: Int

    init(turn: Int, playerIndex: Int = -1, playerName: String, moveDescription: String, score: Int, totalScore: Int) {
        self.id = UUID()
        self.turn = turn
        self.playerIndex = playerIndex
        self.playerName = playerName
        self.moveDescription = moveDescription
        self.score = score
        self.totalScore = totalScore
    }

    enum CodingKeys: String, CodingKey {
        case id, turn, playerIndex, playerName, moveDescription, score, totalScore
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        turn = try c.decode(Int.self, forKey: .turn)
        // Legacy data (match data / saved AI games) predates playerIndex.
        playerIndex = try c.decodeIfPresent(Int.self, forKey: .playerIndex) ?? -1
        playerName = try c.decode(String.self, forKey: .playerName)
        moveDescription = try c.decode(String.self, forKey: .moveDescription)
        score = try c.decode(Int.self, forKey: .score)
        totalScore = try c.decode(Int.self, forKey: .totalScore)
    }
}

// MARK: - Game State Persistence

struct SavedTile: Codable {
    let letter: String
    let isBlank: Bool

    /// Number of tiles on a saved board. "." stands for a square that a move plays through;
    /// it is never a tile, though saves made by old versions can contain it.
    static func count(on board: [[SavedTile?]]) -> Int {
        board.joined().filter { tile in
            guard let letter = tile?.letter else { return false }
            return !letter.isEmpty && letter != "."
        }.count
    }
}

struct SavedPlayer: Codable {
    let name: String
    let isHuman: Bool
    let score: Int
    let rack: [String]
}

struct SavedGameState: Codable {
    let version: Int
    let humanFirst: Bool
    /// How strong the AI is in THIS game. The slider's own value, for the next new game, is a
    /// separate setting (QuackleEngine.skillLevel).
    let skillLevel: Double
    /// Fraction (0–1) of bingo words the AI knows — independent of skillLevel.
    /// Defaults to 0.10 for saves from before the two-slider split.
    let bingoKnowledge: Double
    let board: [[SavedTile?]]
    let players: [SavedPlayer]
    let bag: [String]
    let isGameOver: Bool
    let isHumanTurn: Bool
    /// Consecutive scoreless turns (for the six-scoreless game-end rule). Defaults to
    /// 0 when decoding a payload from before this field existed.
    let scorelessTurns: Int
    /// Current C++ turn number, restored so post-restore moves continue the sequence
    /// (otherwise the bridge restarts at 1 and new history entries collide with saved
    /// ones on the (turn, playerIndex) dedup key). Defaults to 1 for legacy saves.
    let turnNumber: Int
    let moveHistory: [MoveHistoryEntry]

    init(humanFirst: Bool, skillLevel: Double, bingoKnowledge: Double = 0.10,
         board: [[SavedTile?]], players: [SavedPlayer],
         bag: [String], isGameOver: Bool, isHumanTurn: Bool, scorelessTurns: Int = 0,
         turnNumber: Int = 1, moveHistory: [MoveHistoryEntry], version: Int = 1) {
        self.version = version
        self.humanFirst = humanFirst
        self.skillLevel = skillLevel
        self.bingoKnowledge = bingoKnowledge
        self.board = board
        self.players = players
        self.bag = bag
        self.isGameOver = isGameOver
        self.isHumanTurn = isHumanTurn
        self.scorelessTurns = scorelessTurns
        self.turnNumber = turnNumber
        self.moveHistory = moveHistory
    }

    /// Every position has all 100 tiles in the bag, on the board and on the racks. A save that
    /// does not was damaged (old versions could write one) and cannot be played on.
    var isComplete: Bool {
        bag.count + SavedTile.count(on: board) + players.reduce(0) { $0 + $1.rack.count } == 100
    }

    enum CodingKeys: String, CodingKey {
        case version, humanFirst, skillLevel, bingoKnowledge, board, players, bag, isGameOver, isHumanTurn, scorelessTurns, turnNumber, moveHistory
    }

    // Custom decoder: fields added since the first version are optional with a default, so
    // that an older save still loads. Do the same for any field added from now on.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        humanFirst = try c.decode(Bool.self, forKey: .humanFirst)
        skillLevel = try c.decode(Double.self, forKey: .skillLevel)
        bingoKnowledge = try c.decodeIfPresent(Double.self, forKey: .bingoKnowledge) ?? 0.10
        board = try c.decode([[SavedTile?]].self, forKey: .board)
        players = try c.decode([SavedPlayer].self, forKey: .players)
        bag = try c.decode([String].self, forKey: .bag)
        isGameOver = try c.decode(Bool.self, forKey: .isGameOver)
        isHumanTurn = try c.decode(Bool.self, forKey: .isHumanTurn)
        scorelessTurns = try c.decodeIfPresent(Int.self, forKey: .scorelessTurns) ?? 0
        turnNumber = try c.decodeIfPresent(Int.self, forKey: .turnNumber) ?? 1
        moveHistory = try c.decode([MoveHistoryEntry].self, forKey: .moveHistory)
    }
}

// MARK: - Game History (finished-game archive)

/// One finished game: a compact summary plus the final-board snapshot. Stored per-user
/// and synced across that user's own devices via iCloud KVS (see GameHistoryStore).
struct GameRecord: Codable, Identifiable {
    enum Result: String, Codable { case won = "Won", lost = "Lost", tied = "Tie" }

    /// Stable per game: the GKTurnBasedMatch matchID for online games (so the same game
    /// dedups across a user's devices), a fresh UUID for AI games.
    let id: String
    let date: Date
    let isOnline: Bool
    let localName: String
    let opponentName: String
    let localScore: Int
    let opponentScore: Int
    /// Row-major final board: '.' = empty, 'A'–'Z' = a tile, 'a'–'z' = a blank played as
    /// that letter. `cols` is the row width for decoding.
    let board: String
    let cols: Int
    /// How the game came out when the scores do not say: it was forfeited, or Game Center
    /// closed it. Nil for a game that was played to the end.
    var outcome: Result? = nil
    /// True if one of the players gave the game up. (`outcome` says who.)
    var forfeited: Bool? = nil

    var result: Result {
        if let outcome { return outcome }
        if localScore > opponentScore { return .won }
        if localScore < opponentScore { return .lost }
        return .tied
    }

    /// The result as shown in Game History, e.g. "Won" or "Lost (forfeit)".
    var resultLabel: String {
        forfeited == true ? "\(result.rawValue) (forfeit)" : result.rawValue
    }

    /// Decode the compact board into a grid; nil = empty cell.
    func boardGrid() -> [[(letter: String, isBlank: Bool)?]] {
        guard cols > 0 else { return [] }
        var grid: [[(letter: String, isBlank: Bool)?]] = []
        var row: [(letter: String, isBlank: Bool)?] = []
        for ch in board {
            if ch == "." {
                row.append(nil)
            } else {
                row.append((String(ch).uppercased(), ch.isLowercase))
            }
            if row.count == cols { grid.append(row); row = [] }
        }
        if !row.isEmpty { grid.append(row) }
        return grid
    }

    /// Compact-encode a board. Empty/"." cells → '.'; blanks → lowercase.
    static func encodeBoard(_ board: [[SavedTile?]]) -> String {
        var s = ""
        for row in board {
            for tile in row {
                if let tile, !tile.letter.isEmpty, tile.letter != "." {
                    s += tile.isBlank ? tile.letter.lowercased() : tile.letter.uppercased()
                } else {
                    s += "."
                }
            }
        }
        return s
    }
}

/// Minimal key-value abstraction over NSUbiquitousKeyValueStore so GameHistoryStore can be
/// unit-tested against an in-memory fake — the real iCloud KVS shares a process-wide namespace
/// and can't be exercised deterministically. Method names are deliberately distinct from
/// NSUbiquitousKeyValueStore's own overloaded `set`/`dictionaryRepresentation` so the
/// conformance below is unambiguous.
protocol KeyValueStore: AnyObject {
    func data(forKey key: String) -> Data?
    func string(forKey key: String) -> String?
    func setData(_ data: Data, forKey key: String)
    func setString(_ string: String, forKey key: String)
    func removeObject(forKey key: String)
    var allEntries: [String: Any] { get }
    @discardableResult func synchronize() -> Bool
}

extension NSUbiquitousKeyValueStore: KeyValueStore {
    func setData(_ data: Data, forKey key: String) { set(data, forKey: key) }
    func setString(_ string: String, forKey key: String) { set(string, forKey: key) }
    var allEntries: [String: Any] { dictionaryRepresentation }
}

/// Per-user archive of finished games, persisted in iCloud KVS so it syncs across the
/// user's own devices.
///
/// Storage is ONE KVS KEY PER GAME (`ghRec_<id>` → JSON(GameRecord)), NOT a single shared
/// array. This is deliberate: a shared-array read-modify-write is a distributed
/// last-writer-wins blob, so two of the user's devices archiving around the same time can
/// clobber each other's records (a lost update). Per-record keys are naturally convergent —
/// each device only ever writes its OWN game's key, and the same game id resolves to the
/// same record, so there is no shared blob to lose. Deletes use a tombstone (`ghDel_<id>`)
/// so a delete on one device can't be undone by another device re-syncing the record.
@MainActor
@Observable
final class GameHistoryStore {
    private let kvStore: KeyValueStore
    private static let recPrefix = "ghRec_"        // one key per game: ghRec_<id> -> JSON(GameRecord)
    private static let delPrefix = "ghDel_"        // delete tombstone: ghDel_<id>
    private static let legacyKey = "gameHistory"   // old single-array key (migrated away on launch)
    private static let maxDisplay = 200            // newest N surfaced in `games`
    private static let maxStored = 400             // hard cap on stored record keys (KVS allows ~1024)

    /// Newest first.
    private(set) var games: [GameRecord] = []

    /// `store` is injectable so tests can pass an in-memory fake; production uses iCloud KVS.
    init(store: KeyValueStore = NSUbiquitousKeyValueStore.default) {
        self.kvStore = store
        migrateLegacyIfNeeded()
        reload()
        NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
        kvStore.synchronize()
    }

    /// Record a finished game. Idempotent (keyed by id) and convergent across the user's
    /// devices — writes only this game's key, never a shared array.
    func record(_ g: GameRecord) {
        guard let data = try? JSONEncoder().encode(g) else { return }
        // Never resurrect a deliberately-deleted game. A tombstone is never cleared, so no call
        // path (a finished online match re-seen as over, a cross-device re-sync) can re-archive a
        // record the user removed.
        guard kvStore.string(forKey: Self.delPrefix + g.id) == nil else { return }
        kvStore.setData(data, forKey: Self.recPrefix + g.id)
        kvStore.synchronize()
        reload()
    }

    /// Whether a game with this id is already archived OR deliberately deleted (used to dedup
    /// online games by matchID). Tombstone-aware: a deleted id reports `true` so the game-over
    /// archiver won't re-create it. Checks storage directly, reliable beyond the display cap.
    func contains(_ id: String) -> Bool {
        kvStore.data(forKey: Self.recPrefix + id) != nil || kvStore.string(forKey: Self.delPrefix + id) != nil
    }

    func delete(_ g: GameRecord) {
        kvStore.setString("1", forKey: Self.delPrefix + g.id)  // tombstone so it can't re-sync back
        kvStore.removeObject(forKey: Self.recPrefix + g.id)
        kvStore.synchronize()
        reload()
    }

    /// Take a game out again because it turns out not to be over yet. This leaves no tombstone:
    /// the game will be recorded when it does end.
    func retract(_ id: String) {
        kvStore.removeObject(forKey: Self.recPrefix + id)
        kvStore.synchronize()
        reload()
    }

    func deleteAll() {
        // Iterate the STORED record keys, not `games`: `games` is display-capped at maxDisplay
        // while storage holds up to maxStored, so iterating `games` would leave the oldest
        // records behind (and they'd repopulate on the next reload). Tombstone + remove all.
        for key in kvStore.allEntries.keys where key.hasPrefix(Self.recPrefix) {
            let id = String(key.dropFirst(Self.recPrefix.count))
            kvStore.setString("1", forKey: Self.delPrefix + id)
            kvStore.removeObject(forKey: key)
        }
        kvStore.synchronize()
        reload()
    }

    // MARK: - internals

    private func reload() {
        let all = kvStore.allEntries
        let tombstoned = Set(all.keys
            .filter { $0.hasPrefix(Self.delPrefix) }
            .map { String($0.dropFirst(Self.delPrefix.count)) })
        var recs: [GameRecord] = []
        for (k, v) in all where k.hasPrefix(Self.recPrefix) {
            guard let data = v as? Data,
                  let rec = try? JSONDecoder().decode(GameRecord.self, from: data),
                  !tombstoned.contains(rec.id) else { continue }
            recs.append(rec)
        }
        recs.sort { $0.date > $1.date }
        if recs.count > Self.maxStored {
            for g in recs.dropFirst(Self.maxStored) {   // space-prune oldest keys (no tombstone)
                kvStore.removeObject(forKey: Self.recPrefix + g.id)
            }
            recs = Array(recs.prefix(Self.maxStored))
        }
        games = Array(recs.prefix(Self.maxDisplay))
    }

    /// One-time migration off the old single-array `gameHistory` key into per-record keys.
    private func migrateLegacyIfNeeded() {
        guard let data = kvStore.data(forKey: Self.legacyKey),
              let recs = try? JSONDecoder().decode([GameRecord].self, from: data) else { return }
        for r in recs where kvStore.data(forKey: Self.recPrefix + r.id) == nil
            && kvStore.string(forKey: Self.delPrefix + r.id) == nil {   // don't migrate a tombstoned id back
            if let d = try? JSONEncoder().encode(r) { kvStore.setData(d, forKey: Self.recPrefix + r.id) }
        }
        kvStore.removeObject(forKey: Self.legacyKey)
        kvStore.synchronize()
    }
}

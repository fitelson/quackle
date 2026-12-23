import Foundation

struct MultiplayerGameState: Codable {
    let version: Int
    var player1GameCenterID: String
    var player2GameCenterID: String
    var player1DisplayName: String
    var player2DisplayName: String
    let board: [[SavedTile?]]
    let playerScores: [Int]
    let playerRacks: [[String]]
    let bag: [String]
    let currentPlayerIndex: Int
    let turnNumber: Int
    let moveHistory: [MoveHistoryEntry]
    /// Also set by hand on a game that ends without a last move (a forfeit).
    var isGameOver: Bool
    let consecutiveScorelessTurns: Int

    init(
        player1GameCenterID: String,
        player2GameCenterID: String,
        player1DisplayName: String,
        player2DisplayName: String,
        board: [[SavedTile?]],
        playerScores: [Int],
        playerRacks: [[String]],
        bag: [String],
        currentPlayerIndex: Int,
        turnNumber: Int = 1,
        moveHistory: [MoveHistoryEntry],
        isGameOver: Bool,
        consecutiveScorelessTurns: Int
    ) {
        self.version = 1
        self.player1GameCenterID = player1GameCenterID
        self.player2GameCenterID = player2GameCenterID
        self.player1DisplayName = player1DisplayName
        self.player2DisplayName = player2DisplayName
        self.board = board
        self.playerScores = playerScores
        self.playerRacks = playerRacks
        self.bag = bag
        self.currentPlayerIndex = currentPlayerIndex
        self.turnNumber = turnNumber
        self.moveHistory = moveHistory
        self.isGameOver = isGameOver
        self.consecutiveScorelessTurns = consecutiveScorelessTurns
    }

    enum CodingKeys: String, CodingKey {
        case version
        case player1GameCenterID
        case player2GameCenterID
        case player1DisplayName
        case player2DisplayName
        case board
        case playerScores
        case playerRacks
        case bag
        case currentPlayerIndex
        case turnNumber
        case moveHistory
        case isGameOver
        case consecutiveScorelessTurns
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        player1GameCenterID = try container.decode(String.self, forKey: .player1GameCenterID)
        player2GameCenterID = try container.decode(String.self, forKey: .player2GameCenterID)
        player1DisplayName = try container.decode(String.self, forKey: .player1DisplayName)
        player2DisplayName = try container.decode(String.self, forKey: .player2DisplayName)
        board = try container.decode([[SavedTile?]].self, forKey: .board)
        playerScores = try container.decode([Int].self, forKey: .playerScores)
        playerRacks = try container.decode([[String]].self, forKey: .playerRacks)
        bag = try container.decode([String].self, forKey: .bag)
        currentPlayerIndex = try container.decode(Int.self, forKey: .currentPlayerIndex)
        moveHistory = try container.decode([MoveHistoryEntry].self, forKey: .moveHistory)
        turnNumber = try container.decodeIfPresent(Int.self, forKey: .turnNumber)
            ?? MultiplayerGameState.inferredTurnNumber(
                moveHistory: moveHistory,
                currentPlayerIndex: currentPlayerIndex
            )
        // The fields decoded with plain `decode` above have been in the match data from the
        // start. Anything added later needs decodeIfPresent and a default, as here: the other
        // player may still have an older version, and without a default their games would not
        // load ("Failed to load game state").
        isGameOver = try container.decodeIfPresent(Bool.self, forKey: .isGameOver) ?? false
        consecutiveScorelessTurns = try container.decodeIfPresent(Int.self, forKey: .consecutiveScorelessTurns) ?? 0
    }

    private static func inferredTurnNumber(
        moveHistory: [MoveHistoryEntry],
        currentPlayerIndex: Int
    ) -> Int {
        guard let maxTurn = moveHistory.map(\.turn).max(), maxTurn > 0 else {
            return 1
        }

        // In a two-player game, player 2 moves in the same turn number as
        // player 1; the next turn starts when play cycles back to player 1.
        return currentPlayerIndex == 0 ? maxTurn + 1 : maxTurn
    }
}

// MARK: - Comparing copies of a game

extension MultiplayerGameState {
    /// How one copy of an online game compares with another copy of the same game.
    enum Relation {
        case same       // the same moves
        case newer      // the other copy's moves, and more
        case older      // some of the other copy's moves, but not all
        case different  // each has a move that the other lacks
    }

    /// Compares the moves. Each entry in the move list has an id that it keeps for good, so two
    /// different moves made at the same point in the game are not mistaken for one another.
    func relation(to other: MultiplayerGameState) -> Relation {
        let mine = moveHistory.map(\.id)
        let theirs = other.moveHistory.map(\.id)
        if mine.count > theirs.count { return mine.starts(with: theirs) ? .newer : .different }
        if mine.count < theirs.count { return theirs.starts(with: mine) ? .older : .different }
        guard mine == theirs else { return .different }
        // The same list. Go by whose turn it is, in case a move is missing from the list.
        if progress == other.progress { return .same }
        return progress > other.progress ? .newer : .older
    }

    private var progress: Int {
        isGameOver ? .max : 2 * turnNumber + currentPlayerIndex
    }
}

// MARK: - Finished online games

extension GameRecord {
    /// The Game History entry for a finished online game. Pass an `outcome` if the scores do
    /// not decide it.
    init(online state: MultiplayerGameState, matchID: String, localIndex: Int, date: Date,
         outcome: Result? = nil, forfeited: Bool = false) {
        let names = [state.player1DisplayName, state.player2DisplayName]
        self.init(
            id: matchID,
            date: date,
            isOnline: true,
            localName: names[localIndex],
            opponentName: names[1 - localIndex],
            localScore: state.playerScores[localIndex],
            opponentScore: state.playerScores[1 - localIndex],
            board: GameRecord.encodeBoard(state.board),
            cols: state.board.first?.count ?? 0,
            outcome: outcome,
            forfeited: forfeited ? true : nil
        )
    }
}

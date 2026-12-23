import SwiftUI

struct ScoreboardView: View {
    @Environment(QuackleEngine.self) var engine
    @Environment(GameCenterManager.self) var gameCenterManager

    /// Whose turn it is in an online game, or what the game is waiting for.
    private var onlineStatus: String {
        if engine.isLocalPlayerTurn { return "Your turn" }
        if gameCenterManager.hasUnsentMove { return "Sending..." }
        return gameCenterManager.opponentHasJoined ? "Waiting..." : "Waiting for opponent to join"
    }

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                if engine.players.count > 0 {
                    VStack(spacing: 0) {
                        Text(engine.players[0].name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(engine.players[0].name == engine.currentPlayerName ? .blue : .primary)
                        Text("\(engine.players[0].score)")
                            .font(.system(size: 20, weight: .bold))
                    }
                    .frame(maxWidth: .infinity)
                }

                if engine.players.count > 1 {
                    VStack(spacing: 0) {
                        Text(engine.players[1].name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(engine.players[1].name == engine.currentPlayerName ? .blue : .primary)
                        Text("\(engine.players[1].score)")
                            .font(.system(size: 20, weight: .bold))
                    }
                    .frame(maxWidth: .infinity)
                }
            }

            HStack {
                Text("Bag: \(engine.tilesInBag)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Spacer()
                if engine.isGameOver {
                    Text("GAME OVER")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.red)
                } else if engine.gameMode == .multiplayer {
                    Text(onlineStatus)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(engine.isLocalPlayerTurn ? .green : .orange)
                }
                Spacer()
                Text("Turn \(engine.turnNumber)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 8)
        }

    }
}

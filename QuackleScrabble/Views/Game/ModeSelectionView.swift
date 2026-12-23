import SwiftUI

struct ModeSelectionView: View {
    @Environment(QuackleEngine.self) var engine
    @Environment(GameCenterManager.self) var gameCenterManager
    @State private var showReplaceAlert = false

    var body: some View {
        let unfinished = engine.unfinishedAIGame()

        VStack(spacing: 24) {
            Text("Scrabble")
                .font(.system(size: 32, weight: .bold))

            VStack(spacing: 14) {
                if let unfinished {
                    Button {
                        engine.switchToAIGame()
                    } label: {
                        VStack(spacing: 2) {
                            HStack {
                                Image(systemName: "play.fill")
                                Text("Continue AI Game")
                            }
                            .font(.system(size: 18, weight: .semibold))
                            Text(scores(in: unfinished))
                                .font(.system(size: 13))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                }

                Button {
                    if unfinished == nil {
                        engine.startNewGame()
                    } else {
                        showReplaceAlert = true
                    }
                } label: {
                    HStack {
                        Image(systemName: "desktopcomputer")
                        Text("New AI Game")
                    }
                    .font(.system(size: 18, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(unfinished == nil ? .blue : .gray)

                Button {
                    gameCenterManager.findOrCreateMatch()
                } label: {
                    HStack {
                        if gameCenterManager.isFinding {
                            ProgressView()
                                .scaleEffect(0.8)
                            Text("Finding match...")
                        } else {
                            Image(systemName: "wifi")
                            Text(gameCenterManager.playOnlineLabel)
                        }
                    }
                    .font(.system(size: 18, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!gameCenterManager.canUseMultiplayer || gameCenterManager.isFinding)

                if !gameCenterManager.isAuthenticated || !gameCenterManager.canUseMultiplayer {
                    if let error = gameCenterManager.authError {
                        Text("Game Center: \(error)")
                            .font(.system(size: 12))
                            .foregroundColor(.red)
                    } else {
                        Text("Signing into Game Center...")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .frame(width: 240)
        }
        .padding()
        .alert("Start a New AI Game?", isPresented: $showReplaceAlert) {
            Button("Start New Game", role: .destructive) {
                engine.startNewGame()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Your unfinished game against the AI will be lost.")
        }
    }

    /// E.g. "You 120 – AI 98"
    private func scores(in game: SavedGameState) -> String {
        game.players.sorted { $0.isHuman && !$1.isHuman }
            .map { "\($0.name) \($0.score)" }
            .joined(separator: " \u{2013} ")
    }
}

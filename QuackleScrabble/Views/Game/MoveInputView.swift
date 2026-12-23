import SwiftUI

struct MoveInputView: View {
    @Environment(QuackleEngine.self) var engine
    @Environment(GameCenterManager.self) var gameCenterManager
    @State private var showPassConfirmation = false
    @State private var showForfeitAlert = false

    var body: some View {
        let canAct = engine.isLocalPlayerTurn && !engine.isGameOver
        let isPlayingOnline = engine.gameMode == .multiplayer && !engine.isGameOver

        VStack(spacing: 8) {
            // Row 1: Moves, History, New, and the menu
            HStack(spacing: 10) {
                Button("Moves") {
                    engine.generateTopMoves()
                }
                .font(.system(size: 15))
                .buttonStyle(.bordered)
                .disabled(!canAct)

                Button("History") {
                    engine.showMoveHistory()
                }
                .font(.system(size: 15))
                .buttonStyle(.bordered)

                Button("New") {
                    if isPlayingOnline {
                        showForfeitAlert = true
                    } else {
                        // Nothing is lost yet: the start screen offers to continue this game.
                        engine.showModeSelection = true
                    }
                }
                .font(.system(size: 15))
                .buttonStyle(.bordered)

                Menu {
                    Button("AI Skill: \(String(format: "%.1f", engine.skillLevel)) · Bingo \(Int(round(engine.bingoKnowledge * 100)))%") {
                        engine.activeSheet = .skillSlider
                    }
                    if engine.gameMode == .multiplayer {
                        Button("Switch to AI Game") {
                            engine.switchToAIGame()
                        }
                    }
                    if !isPlayingOnline && gameCenterManager.canUseMultiplayer {
                        Button(gameCenterManager.playOnlineLabel) {
                            engine.saveGameState()
                            gameCenterManager.findOrCreateMatch()
                        }
                        .disabled(gameCenterManager.isFinding)
                    }
                    Button("Game History") {
                        engine.activeSheet = .pastGames
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15))
                }
                .buttonStyle(.bordered)
            }

            // Row 2: Shuffle, Exchange, Pass
            HStack(spacing: 10) {
                Button("Shuffle") {
                    engine.shuffleRack()
                }
                .font(.system(size: 15))
                .buttonStyle(.bordered)

                Button("Exchange") {
                    engine.enterExchangeMode()
                }
                .font(.system(size: 15))
                .buttonStyle(.bordered)
                .disabled(!canAct || engine.tilesInBag < 7)

                Button("Pass") {
                    showPassConfirmation = true
                }
                .font(.system(size: 15))
                .buttonStyle(.bordered)
                .disabled(!canAct)
            }
        }
        .alert("Pass Turn?", isPresented: $showPassConfirmation) {
            Button("Pass", role: .destructive) {
                engine.pass()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Are you sure you want to pass your turn?")
        }
        .alert(gameCenterManager.opponentHasJoined ? "Forfeit Match?" : "Cancel Match?", isPresented: $showForfeitAlert) {
            Button(gameCenterManager.opponentHasJoined ? "Forfeit" : "Cancel Match", role: .destructive) {
                gameCenterManager.forfeitMatch()
            }
            Button("Keep Playing", role: .cancel) { }
        } message: {
            Text(gameCenterManager.opponentHasJoined
                 ? "This ends the online game, and your opponent wins. To play against the AI in the meantime, choose Switch to AI Game in the \u{2026} menu instead."
                 : "Your opponent has not joined this online game yet.")
        }
    }
}

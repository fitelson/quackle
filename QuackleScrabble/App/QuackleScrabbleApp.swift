import SwiftUI

@main
struct QuackleScrabbleApp: App {
    @State private var engine = QuackleEngine()
    @State private var gameCenterManager = GameCenterManager()
    @State private var historyStore = GameHistoryStore()
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    #endif

    var body: some Scene {
        #if os(macOS)
        // One window: there is one game, and a second window would show the same one.
        Window("Scrabble", id: "main") { content }
            .defaultSize(width: 500, height: 870)
            .windowResizability(.contentMinSize)
            .onChange(of: scenePhase) { _, phase in scenePhaseChanged(to: phase) }
        #else
        WindowGroup { content }
            .onChange(of: scenePhase) { _, phase in scenePhaseChanged(to: phase) }
        #endif
    }

    private var content: some View {
        ContentView()
            .environment(engine)
            .environment(gameCenterManager)
            .environment(historyStore)
            .onAppear(perform: start)
    }

    /// Runs every time a window opens. Both calls do nothing after the first time.
    private func start() {
        // The unit tests run inside the app and set up their own engine. There is only one
        // bridge, so the app must leave it alone.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        gameCenterManager.engine = engine
        engine.historyStore = historyStore
        gameCenterManager.authenticate()
        engine.initialize()
    }

    private func scenePhaseChanged(to phase: ScenePhase) {
        if phase == .active {
            gameCenterManager.retryPendingTurn()
        } else {
            engine.cancelDrag()  // the system drops it without telling us
            engine.saveGameState()
        }
    }
}

#if os(macOS)
/// Keeps the app running when its window is closed. (An app with a single `Window` would quit.)
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
#endif

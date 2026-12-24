# QuackleScrabble

Scrabble for iPhone and Mac: SwiftUI on top of the Quackle C++ engine. You play the AI, or one other person through Game Center.

These notes hold what the code cannot say by itself: decisions, the causes of old bugs, and rules that are easy to break. Before changing a part of the app, read its section.

## Build

The Xcode project is not in git. It is generated from `project.yml`, which is also where settings and entitlements belong. Generate it after cloning, and whenever a file is added or removed.

```bash
xcodegen generate

# iPhone simulator
xcodebuild -project QuackleScrabble.xcodeproj -scheme QuackleScrabble -destination 'platform=iOS Simulator,name=iPhone 17' build

# Mac (-allowProvisioningUpdates because of the Game Center entitlement)
xcodebuild -project QuackleScrabble.xcodeproj -scheme QuackleScrabble -destination 'platform=macOS' -allowProvisioningUpdates build
```

- iOS 17, macOS 14; iPhone only, upright only. Swift 5.9 language mode, C++17.
- Bundle ID `com.bef.quacklescrabble`. The product and the module are called `Scrabble`, so tests use `@testable import Scrabble`.
- Do not raise `CFBundleVersion` (now 3) without a reason: at the first launch of a build with another number, the app throws away the saved AI game (`lastAppBuild` in UserDefaults).
- Leave `CFBundleShortVersionString` at 1.0, too. App Store Connect has a setting for which versions of a game can be matched with each other, and it is not known whether Game Center would keep a 1.1 apart from a 1.0.
- Errors that an editor shows, such as "No such module 'XCTest'", are often false. `xcodebuild` decides.

### Installing

- The app is signed for development. **The certificate runs out on 2027-03-24 and the profiles on 2027-03-30.** After that, installed copies should be expected not to open any more. Build and install again before then, on the devices of both players.
- Both players should get a new version on the same day. The version from December 2026 can also play with the one from May 2026 (tried with an earlier form of the online simulation), but the old one still has its faults: if both start a game at the same moment, they may go on waiting for each other in two games; it can overwrite a newer move with an old one; and it gives a player only a week for a move.
- iPhone: build the app, connect the iPhone by cable and unlock it, and install. The saved game stays on the iPhone. The iPhones of both players are in the profile.

  ```bash
  xcodebuild -project QuackleScrabble.xcodeproj -scheme QuackleScrabble -configuration Release -destination 'generic/platform=iOS' -derivedDataPath /tmp/scrabble-iphone -allowProvisioningUpdates build
  xcrun devicectl list devices    # shows the name of the iPhone
  xcrun devicectl device install app --device "NAME" /tmp/scrabble-iphone/Build/Products/Release-iphoneos/Scrabble.app
  ```

- Mac: build with `-configuration Release`, quit Scrabble, `rm -rf /Applications/Scrabble.app`, and then `cp -R` the new one there. Copying over the old bundle is not enough, because macOS may go on running the old binary. `sudo` is not needed as long as the bundle belongs to the user.
- Never keep another copy in /Applications, not even a hidden one: macOS may open that one instead. Nineteen of them had piled up by December 2026.

### Tests

```bash
xcodebuild -project QuackleScrabble.xcodeproj -scheme QuackleScrabble -destination 'platform=iOS Simulator,name=iPhone 17' test
```

- `ModelTests` (40): saved formats, Game History, the geometry of the board, the AI settings.
- `EngineTests` (28): real games through `QuackleEngine` and the bridge, with restarts, the end of the game, and online games from the deal to the end.
- Run them in the simulator, not on the Mac: the tests run inside the app, and there that would be the real app with the player's own data.
- There is one bridge per process, but each engine only waits for its own AI. `launch()` and `tearDown()` in `EngineTests` therefore let the AI finish before the next engine starts. Without that, the tests crashed now and then on a busy computer.
- Nothing in the project tests the views.

### The online simulation

```bash
tools/online-simulation/run.sh            # all scenarios, and then six random games: about a minute
tools/online-simulation/run.sh list       # the scenarios, and what happens in each
tools/online-simulation/run.sh replyLost  # only this one
```

- It runs the app's own code, without the views, on several devices of both players in one process. Game Center, iCloud, UserDefaults and the clock have stand-ins, so nothing real is touched. The clock runs 20 times as fast as in reality, and 60 times in the random games.
- Run it after every change to the online code or to the saving of games. When a new fault turns up, first write a scenario that shows it (`Scenarios.swift`).
- `Checks.swift` contains what must be true at any moment. For example, no device erases moves, and the saved AI game only grows. These checks run in every scenario and in the random games.
- In the random games, the players tap at random, and Game Center makes mistakes. A seed does not give exactly the same game again, because the devices run on real threads. If one fails, its log shows what happened.
- `run.sh` compiles copies of the app's sources with two changes: every device has a bridge of its own, and `FamilyMultiplayer` is not private.
- The stand-in for Game Center behaves as described under "What Game Center does". The real one may do something else. So after a change, the online code also needs a try with both accounts.

## Structure

- `QuackleScrabble/App/`: `QuackleScrabbleApp` (start-up, the Mac window); `ContentView.swift` with `ContentView` (chooses the screen, shows messages), `GameView`, `TurnActionsView`, `WaitingForOpponentView` and the sheets
- `QuackleScrabble/Bridge/`: `QuackleBridge` (Obj-C++, the only code that touches Quackle's classes) and `QuackleEngine` (the game as the views see it)
- `QuackleScrabble/Model/GameState.swift`: saved formats, `GameRecord`, `GameHistoryStore`
- `QuackleScrabble/Multiplayer/`: `GameCenterManager` and `MultiplayerGameState` (the data of an online game)
- `QuackleScrabble/Views/`: board (with `BoardLayout`), rack, start screen (`ModeSelectionView`), buttons, scoreboard, the opponent's rack and flying tiles
- `libquackle/`: Quackle, with a few changes (see below)
- `data/`: the dictionary, the alphabet and the strategy tables
- `tools/bingo_calib.py`: computes `kBingoQuantile` from the dictionary
- `tools/online-simulation/`: the online simulation (see above)

## Engine and bridge

- `QuackleBridge.shared()` holds one C++ game, and the app has one `QuackleEngine`.
- **Threads.** The AI's move and the loading of the dictionary run on the serial `bridgeQueue`; everything else uses the bridge on the main thread. Therefore:
  - Whatever replaces the game first calls `cancelAIWork()` (part of `prepareForGame`) and then does its work in `withBridgeSync`. Otherwise the game is deleted while the AI is using it.
  - `aiGeneration` goes up with every new or loaded game, so that an AI move for an earlier game is recognized and dropped.
  - `bridgeQueueBusy` is true only while the AI is computing. `saveGameState` does nothing then, because the position is changing. Do not put the same check into `refreshState`: right after `withBridgeSync` the flag can still be true although the queue is free, and a loaded game would not be shown.
  - Do not use `Task.detached` for the bridge.
- **What the views show is stored.** `@Observable` does not notice changes inside C++, so a computed property that asks the bridge goes stale on screen. `refreshState` copies everything into stored properties.
- **Exceptions.** A C++ exception must not reach Objective-C, so every bridge method that runs Quackle code which can throw catches them. Methods that return collections return empty ones after an error, methods that return an object return nil.
- `readPosition` reads the whole position in one go. `recordPosition` also adds to the move list, saves the game and archives it. `refreshState` does all that and updates the screen. Never save from `engine.board`: it lags behind while the opponent's tiles are flying, and such a save used to be damaged.
- **The move list** grows in `moveHistory` (`appendLatestMoveToHistory`), in both kinds of games. Never replace it with the bridge's: that one only has the moves since the last restore. An entry is identified by turn and player index, not by name.
- A line in the move list never names exchanged tiles, because the list of an online game travels to the opponent (`describeMove`).
- The messages "GADDAG file not found" and "Could not open … bogowin" are normal. Neither file is included. Without the GADDAG, moves are found a little more slowly.
- `LetterString` holds at most 40 letters. Use `LongLetterString` for the bag. `Bag()` starts with all 100 tiles: call `clear()` before `toss()`.

### Restoring a game

`restoreGame…` (AI) and `restoreTwoHumanGame…` (online) follow the same rules:

1. Bag, racks, turn and so on come first, and the board last. Placing the board can fail, and must not leave a game that mixes the saved scores with a new bag.
2. If anything throws, the whole game is thrown away. The caller notices because `numberOfPlayers` is 0.
3. Both `setCurrentPlayer` and `setPlayerOnTurn` are needed.
4. At the end, `setCurrentPosition(currentPosition().location())`. A position's place in the history is (player, turn number). `addPosition()` notes the place before the saved values are set. Without this call, the next move erases the restored position and starts with an empty board, a full bag and turn 1. That was the cause of "tiles disappear after switching games".

**The played-through mark** (`.`, value 2) stands in a move for a tile that is already on the board. It must never become a tile on the board, on screen or in a saved game. `letterAtRow:`, both restore methods and `readPosition` all keep it out.

### The end of a game

- When the game ends, Quackle adds the bonus for unplayed tiles as an extra move. That bonus is not in `score(forPlayerIndex:)`, only in `finalScore(forPlayerIndex:)`, and only until the game is restored. So it has to be saved with the score, which `readPosition` does.
- The bridge accepts no move after the end (`canCommit`). Quackle would take it as a sign that the game goes on, and forget the bonus.

### Changes to Quackle

Each changed file says at the top what was changed and when; the GPL asks for that. Keep it up to date.

- `NormalPlayer` (`computerplayer.*`, `computerplayercollection.cpp`) is this project's own. Quackle does not have it.
- `Game::addPosition()` calls `incrementTurn()` without the history. With it, Quackle recounts the tiles from counters that start afresh when a game is restored. Near the end of a game that had been restored early, tiles jumped from one rack to the other: the bonus was wrong, or the game did not end. **Do not put it back when updating Quackle.** `testEndOfGamesRestartedEarly` checks it.
- `incrementTurn()` refills the rack before it checks for six scoreless turns, so that an exchange as the last of them counts the tiles just drawn.
- `game.h`: `setTurnNumber` is public; `setScorelessTurnsInARow` and `setGameOver` are new.
- `move.cpp`: an assertion that no two moves in a list are alike is gone.

## Board, rack and dragging

- Tiles are moved with a `DragGesture` in the coordinate space "game" (defined in `GameView`), not with the system's drag and drop.
- `BoardLayout` alone knows where the squares are, zoomed or not. The board is drawn with it, drops are looked up with it, and the opponent's tiles fly to where it says. It also limits panning. Do not calculate positions anywhere else: when three places did so, tiles landed in the wrong row.
- `TurnActionsView` always has the same height, so that the board does not change its size when Submit appears.
- At the start of a turn, `TurnActionsView` says if the opponent has just exchanged tiles or passed (`opponentsExchangeOrPass`), because the board does not show it: "They exchanged 3 tiles", or "The AI passed". The text comes from the last line of the move list, so it depends on the words in `describeMove`.
- A drag can be cancelled by the system, for example by a call, without `onEnded`. The views then call `cancelDrag()`. After a normal end that does nothing.
- `resetTransientInteractionState` ends whatever the player was in the middle of (a drag, an exchange, choosing a letter) when the turn ends, an exchange begins, or another position arrives.
- During the opponent's turn in an online game, tiles may be placed to try out a move. Its score is shown, but it cannot be played. `scoreMoveStringIgnoringRack` ignores only the rack check.
- With VoiceOver, a tile is picked up with one tap and placed with another (`togglePickedUp`, `activateSquare`). A view with only an `onTapGesture` cannot be used with VoiceOver on the Mac: it needs an `accessibilityAction` as well.
- While tiles are flying, `BoardView` hides their target squares, or they would be seen twice. If the player has zoomed in somewhere else, they fade away at the edge of the board.
- One `.sheet(item:)` with `ActiveSheet`, never several `.sheet(isPresented:)` on one view.
- To tell the player something, call `showError` or `showNotice`. `ContentView` shows the messages as alerts, on whichever screen is up, one after the other. When there was only room for one, a message that came while another was on screen was lost.
- Submit uses a `Text` with `.fixedSize()`: on the Mac, the score was cut off without it.
- The message "_UIReparentingView" in the console is a known problem of SwiftUI menus. Ignore it.

## The AI

- Two independent settings, both from 0 to 1:
  - `skillLevel` (default 0.5): how good the moves are. It takes effect in the next new game; the running one keeps `gameSkillLevel`. Quackle's `NormalPlayer` gets a mean loss of 20/10/2 and a deviation of 8/6/2 points at 0/0.5/1, with straight lines in between.
  - `bingoKnowledge` (default 0.10): which bingos the AI knows. It takes effect at once.
- A bingo is known if its word is among the likeliest `bingoKnowledge` of all words **of the same length**, by the number of ways to draw its letters. The word is the whole word on the board (7 to 15 letters), not just the seven tiles laid. The result is always the same for the same word, and a higher setting only adds words. The table `kBingoQuantile` comes from the dictionary; run `tools/bingo_calib.py` again if that changes.
- The AI takes the best 100 moves and chooses from those that it knows. With fewer candidates, a rich rack leaves nothing but bingos. If it knows none of the 100, it goes through every legal move, and plays a bingo it does not know only if there is nothing else.
- `haveComputerPlay…` returns nil unless it is the computer's turn. It must never move for the player.
- The move is saved as soon as the AI has made it, before its tiles have flown to the board.

## Saving the AI game

- The keys in UserDefaults are `savedGameState`, `aiSkillLevel` and `aiBingoKnowledge`. The game is saved after every move and when the app goes to the background.
- `loadedGame` says which kind of game the bridge holds, and only an AI game is saved. `gameMode` cannot be used for that: it is `.ai` again as soon as an online game has been left, when the bridge still holds the online game. A forfeited game used to be saved over the AI game that way. While an online game waits for its first position (`isWaitingForOnlineGame`), `loadedGame` is `.none`, and no move is accepted.
- A save must have exactly 100 tiles on the board, on the racks and in the bag (`isComplete`), or it is dropped.
- New fields in `SavedGameState` and `MultiplayerGameState` must be read with `decodeIfPresent`, or older games can no longer be opened.
- "New" and the start screen lose nothing: the start screen offers "Continue AI Game", and asks before a new game replaces the old one.

## Online play

`GameCenterManager` does all of it. Only two accounts can play each other: their IDs are in `FamilyMultiplayer`, and matches with anybody else are ignored (`isAllowedMatch`).

### What Game Center does

- `find(for:)` returns a match in which it is the local player's turn: either one that somebody else has opened, or a new one. **Others are offered a match only after its creator has finished the first turn.**
- `matchData` can be nil although there is some. Ask with `loadMatchData()` before taking a match for a new one. `load(withID:)` can return an old copy.
- `endTurn` does not check anything: whoever is on turn replaces the whole game.
- `endMatchInTurn` needs an outcome for every player (after a tie, `.tied` for both). After a player has quit, the match stays open until the other one ends it. `remove()` is only for matches that are over.
- A match with an empty seat has the status `.matching`. It is going on like any other.
- Without `GKTurnTimeoutNone`, a player who does not move for a week is out.
- Inviting a certain player does not work: that needs `loadFriends()` or `loadPlayers(forIdentifiers:)`, and both return nothing for these accounts, although they are friends. Hence `find(for:)` without recipients, and no `NSGKFriendListUsageDescription` in Info.plist.

### Starting a game

- **Whoever starts the game only deals, and the other player moves first.** The deal is the first turn and is sent at once (`deal`), so that the other player can join. In older versions the starter made the first move. Until it was sent, the other player could not join, and got a match of their own: that is how two separate games came about.
- "Play Online" (`goOnline`): send an unsent move first; show how the last game ended, if the player has not seen it; go to the live game, if there is one (`bestLiveMatch`: joined ones first, then the one played last); otherwise `findMatch`.
- If both start at the same moment, each waits in a match of their own. Then one of them has to look for the other's match (`opponentsMatch`) and move there (`moveOn`). The poll does that, 5 and 30 seconds after the match was opened. The "owner", the account with the smaller ID, leaves it to the other player at first, or they could swap places, and looks after 5 and 15 minutes, in case the other app is closed or old.
- Do not look more often than necessary: it is done with `find(for:)`, which makes a new match if the opponent has not opened one. That match is withdrawn at once.
- If there are two matches that both players have joined, both go on in the one played last.
- Matches of our own that nobody has joined are withdrawn (`withdraw`), never ones that have been joined. If it is still our turn, the match is ended and not quit: quitting would pass the turn on, and so offer it to the other player. Only if Game Center refuses to end it does the app quit after all.
- A game can be in Game History and still be open on Game Center, if its last move was made on another device and has not been sent from there. "Play Online" goes back to that game. Otherwise the opponent would wait for ever.

### Sending a move

- The move is first stored as `pendingTurn` (UserDefaults), then sent, and deleted only when it has arrived. It is tried three times, then again every 10 seconds, whatever the player is doing, and also at launch and when the app comes to the front. Only one is sent at a time.
- Before sending, `relation(to:)` compares our game with the one on Game Center. If that one already has the move or more, there is nothing to send. If it has gone on differently, for example on another device of the same player, our move is dropped and the player is told. Without this comparison, a late retry erased newer moves.
- `endMatchInTurn` sends the last move of a game, with the outcomes. It is kept until the match has really ended.

### Receiving

- During an online game the app asks every 3 seconds (`pollForMatchUpdate`), because events from Game Center do not always come.
- An answer that lacks a move we have already seen is ignored for 30 seconds: it may be an old copy. If a match is missing from the list, that counts only after three answers in a row. In both cases the app then also asks for this one match before it believes the answer.
- News changes the screen only if that online game is on it (`isOnScreen`). It must never pull the player out of the AI game or the start screen.
- `finish` deals with a match that is over, however the app learns of it, whether by poll, by event, at launch or through "Play Online". It puts the game into Game History, tells the player once how it ended, if it is the game they were in, and ends the match if the opponent has only quit. A game in which not both players have made a move was only cancelled (`wasPlayed`), and is not recorded.
- `MultiplayerGameState` is checked (100 tiles, two players, 15×15) before the game on screen is replaced (`isStructurallyValidMultiplayerState`).

### Several devices

- `activeMatchID` in iCloud's key-value store tells the user's other devices which match to open. It is separate for each Apple ID, so it never reaches the other player. Never store the ID of a match that has not been dealt: each device then stayed in its own empty match.
- The AI game and the online game exist side by side. "Switch to AI Game" does not give up the online one, and the callback `onMultiplayerMoveCommitted` must survive the switch.

## Game History

- Each finished game has a key of its own in iCloud's key-value store, `ghRec_<id>`. With one shared list, two devices could overwrite each other's games.
- Deleting leaves a mark, `ghDel_<id>`. `contains` and `record` respect it, or a deleted online game would come back, since Game Center goes on listing it. `retract` takes a game out without such a mark, when it turns out not to be over.
- 200 games are shown and at most 400 kept. `deleteAll` goes through the stored keys, not through the 200 shown. (So far, nothing in the app calls it.)
- An online game is stored under its match ID, so it appears once, no matter which device records it first. `archiveIfOver` records games that end on this device, and `finish` those that end elsewhere.
- Tests use an in-memory `KeyValueStore`.

## The Mac app

- There is one `Window`, not a `WindowGroup`: every window would show the same game, and opening another one used to load everything again and crash. `initialize()` and `authenticate()` do nothing the second time.
- Closing the window does not quit the app (`AppDelegate`), and the game goes on when it is opened again.

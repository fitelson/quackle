# Quackle

A personal Scrabble app for iPhone and Mac, built with SwiftUI and the [Quackle](https://github.com/quackle/quackle) C++ engine.

## Features

### Two kinds of games

- **Play the AI**, which has two independent settings: *AI Skill* (how good its moves are) and *Bingo vocabulary* (how many of the bingos it knows, common words first)
- **Play online** against one other person, through Game Center. The app is made for two particular accounts and does not play with others.

You can have one game of each kind going on, and switch between them.

### Playing

- **Drag and drop**: drag tiles to the board, about the board and back to the rack. With VoiceOver, tap a tile and then a square.
- **Rack**: drag tiles to reorder them, or shuffle them
- **Checked as you go**: a valid move turns green and an invalid one red, and Submit shows the score
- **Blank tiles**: choose the letter from a grid
- **Exchange** and **pass**: the other player is told that you passed, or how many tiles you exchanged, but not which ones
- **Top Moves**: the 50 best moves for your rack
- **History**: all moves of the game so far
- **Game History**: every finished game against the AI or online, with the date, the opponent, the scores and the final board. It is synced between your own devices through iCloud.
- **Zoom**: double-tap (or double-click) the board to zoom in, and drag to move it about
- **Animated moves**: the opponent's tiles turn over and fly to the board
- A coin flip decides who begins against the AI
- The game against the AI is saved after every move
- The dictionary is Collins Scrabble Words 2019 (CSW19)

### Online play

- Either player can start a game. Whoever starts it deals, and the other player makes the first move.
- If both players start a game at the same moment, the app brings them together in one of the two.
- A move that cannot be sent is kept, even if the app is closed, and sent as soon as possible. It never replaces newer moves.
- During the opponent's turn you can try out moves and see what they would score.
- The same game can be open on several of your devices.
- When a game ends or the opponent forfeits, you are told so, even if you were not looking at it, and the game goes into Game History.

## Requirements

- Xcode 16.3 or later
- iOS 17 or later, macOS 14 or later
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- For online play: an Apple Developer account, and the two configured Game Center accounts (`FamilyMultiplayer` in `GameCenterManager.swift`). They do not have to be friends on Game Center.

## Build

The Xcode project is generated from `project.yml`.

```bash
xcodegen generate

# iPhone simulator
xcodebuild -project QuackleScrabble.xcodeproj -scheme QuackleScrabble \
  -destination 'platform=iOS Simulator,name=iPhone 17' build

# Mac
xcodebuild -project QuackleScrabble.xcodeproj -scheme QuackleScrabble \
  -destination 'platform=macOS' -allowProvisioningUpdates build

# Tests
xcodebuild -project QuackleScrabble.xcodeproj -scheme QuackleScrabble \
  -destination 'platform=iOS Simulator,name=iPhone 17' test

# Online simulation: the online code on several devices, with a stand-in for Game Center
tools/online-simulation/run.sh
```

Installed copies are signed for development and work only until the certificate runs out (now 24 March 2027). [CLAUDE.md](CLAUDE.md) says how to install the app, and explains how it works and why.

## Project structure

```
QuackleScrabble/
  App/            — app start, screens and sheets
  Bridge/         — QuackleBridge (Objective-C++) and QuackleEngine
  Model/          — saved formats and Game History
  Multiplayer/    — GameCenterManager and the data of an online game
  Views/          — board, rack, start screen, buttons, scoreboard, animation
  Assets.xcassets — app icon (iPhone and Mac)
QuackleScrabbleTests/ — unit tests, including whole games
libquackle/       — Quackle's C++ sources, slightly changed
data/             — dictionary, alphabet and strategy tables
tools/            — the online simulation, and bingo_calib.py, which computes the table for the bingo vocabulary
project.yml       — XcodeGen project description
```

## Acknowledgments

This app uses the [Quackle](https://github.com/quackle/quackle) crossword game engine, created by **Jason Katz-Brown**, **John O'Laughlin** and **John Fultz**. Quackle is released under the [GPL v3 or later](https://www.gnu.org/licenses/gpl-3.0.html). The files in `libquackle/` that this project has changed say so at the top, with the dates. The AI player used here, `NormalPlayer`, is an addition of this project. The app as a whole is released under the same license (see [LICENSE](LICENSE)).

The word list is Collins Scrabble Words 2019, © HarperCollins Publishers Ltd 2019 (see `data/lexica/copyrights.txt`).

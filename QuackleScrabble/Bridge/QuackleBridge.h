#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface QBTileInfo : NSObject
@property (nonatomic) int row;
@property (nonatomic) int col;
@property (nonatomic, copy) NSString *letter;
@property (nonatomic) int points;
@property (nonatomic) BOOL isBlank;
@end

@interface QBMoveInfo : NSObject
@property (nonatomic, copy) NSString *moveDescription;
@property (nonatomic) int score;
@property (nonatomic) double equity;
@property (nonatomic) int moveType; // Quackle's Move::Action: 0=place, 2=exchange, 4=pass, 8=nonmove
@property (nonatomic, copy) NSArray<QBTileInfo *> *placedTiles; // tiles placed on board (Place moves only)
@end

@interface QBHistoryEntry : NSObject
@property (nonatomic) int turn;
@property (nonatomic) int playerIndex;
@property (nonatomic, copy) NSString *playerName;
@property (nonatomic, copy) NSString *moveDescription;
@property (nonatomic) int score;
// YES for the row Quackle adds when the game ends: the points for unplayed tiles.
// That bonus is not in scoreForPlayerIndex:, only in finalScoreForPlayerIndex:.
@property (nonatomic) BOOL isEndBonus;
@end

@interface QuackleBridge : NSObject

+ (instancetype)shared;

// Initialization, in stages (for progress reporting). Once finalized, the stages do nothing:
// running them again would free tables that a move search may be reading.
- (void)initStage1SetupWithDataPath:(NSString *)dataPath;
- (BOOL)initStage2LoadDawg:(NSString *)lexicon;
- (BOOL)initStage3LoadGaddag:(NSString *)lexicon;
// NO if any strategy table is missing. The AI still plays, but judges moves less well.
- (BOOL)initStage4LoadStrategy:(NSString *)lexicon;
- (void)initStageFinalize;

// Game management
- (void)startNewGameWithHumanName:(NSString *)name
                       aiMeanLoss:(double)meanLoss
                         aiStdDev:(double)stdDev;

// Board state
- (int)boardRows;
- (int)boardCols;
- (NSString *)letterAtRow:(int)row col:(int)col;
- (BOOL)isBlankAtRow:(int)row col:(int)col;
- (BOOL)isVacantAtRow:(int)row col:(int)col;
- (int)letterMultiplierAtRow:(int)row col:(int)col;
- (int)wordMultiplierAtRow:(int)row col:(int)col;

// Players
- (BOOL)isCurrentPlayerHuman;
- (int)scoreForPlayerIndex:(int)index;
// Endgame-adjusted score: at game over, includes the unplayed-tiles (deadwood)
// bonus/penalty that Quackle stages but does not fold into the raw score. Equals
// the raw score when the game is not over. Use this for ALL terminal scoring
// (final scoreboard, win/loss/tie). NOTE: the adjustment is only reconstructable
// while the bonus move is still staged (i.e. right after the final commit, before
// any restore) — capture/persist it at save/export time, not after a reload.
- (int)finalScoreForPlayerIndex:(int)index;
- (NSString *)nameForPlayerIndex:(int)index;
- (int)numberOfPlayers;
- (BOOL)isGameOver;
- (int)turnNumber;
- (int)scorelessTurns;

// Move operations
// Convention: collection methods return empty arrays on error/no-data;
// single-object methods (haveComputerPlay) return nullable nil on error.
- (NSArray<QBMoveInfo *> *)kibitzMoves:(int)count;
- (int)validateMoveString:(NSString *)moveString;
- (int)scoreMoveString:(NSString *)moveString;
- (int)scoreMoveStringIgnoringRack:(NSString *)moveString;
// These return whether a move was actually committed. (NO if it was refused, e.g. because the
// game is over, or an exchange of no tiles or with fewer than 7 tiles in the bag.)
- (BOOL)commitMoveString:(NSString *)moveString;
- (BOOL)commitPass;
- (BOOL)commitExchangeWithTiles:(NSString *)tiles;

// AI play
// bingoKnowledge (0..1): the fraction of all bingos that the AI knows. It knows the words whose
// letters are the likeliest to be drawn, compared with the other words of the same length.
- (nullable QBMoveInfo *)haveComputerPlayWithBingoKnowledge:(double)bingoKnowledge;

// History
- (NSArray<QBHistoryEntry *> *)moveHistory;

// Current player index (0 or 1)
- (int)currentPlayerIndex;

// Save/Restore
- (NSArray<NSString *> *)rackForPlayerIndex:(int)index;
- (NSArray<NSString *> *)bagTiles;
- (void)restoreGameWithHumanName:(NSString *)name
                      humanFirst:(BOOL)humanFirst
                      aiMeanLoss:(double)meanLoss
                        aiStdDev:(double)stdDev
                    boardLetters:(NSArray<NSArray<NSString *> *> *)boardLetters
                     boardBlanks:(NSArray<NSArray<NSNumber *> *> *)boardBlanks
                    playerScores:(NSArray<NSNumber *> *)scores
                     playerRacks:(NSArray<NSArray<NSString *> *> *)racks
                        bagTiles:(NSArray<NSString *> *)bag
            currentPlayerIsHuman:(BOOL)humanTurn
                  scorelessTurns:(int)scorelessTurns
               currentTurnNumber:(int)turnNumber
                        gameOver:(BOOL)gameOver;

// Multiplayer (two human players)
- (void)startNewTwoHumanGameWithPlayer1:(NSString *)name1
                                player2:(NSString *)name2;

- (void)restoreTwoHumanGameWithPlayer1:(NSString *)name1
                               player2:(NSString *)name2
                          boardLetters:(NSArray<NSArray<NSString *> *> *)boardLetters
                           boardBlanks:(NSArray<NSArray<NSNumber *> *> *)boardBlanks
                          playerScores:(NSArray<NSNumber *> *)scores
                          playerRacks:(NSArray<NSArray<NSString *> *> *)racks
                              bagTiles:(NSArray<NSString *> *)bag
                    currentPlayerIndex:(int)currentIdx
                      currentTurnNumber:(int)turnNumber
                         scorelessTurns:(int)scorelessTurns
                               gameOver:(BOOL)gameOver;

@end

NS_ASSUME_NONNULL_END

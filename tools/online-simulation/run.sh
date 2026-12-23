#!/bin/zsh
# The online simulation: the app's own code on several devices, with a stand-in for Game Center.
# See "The online simulation" in CLAUDE.md.
#
#   run.sh                     all scenarios, and then six random games
#   run.sh NAME...             only these scenarios
#   run.sh random SEED COUNT   random games with the seeds from SEED on
#   run.sh list                the scenarios, and what happens in each
#
# The program and the logs go to a temporary folder, so that they do not end up in Dropbox.
set -e
setopt null_glob
here=${0:A:h}
out=${${TMPDIR:-/tmp}%/}/scrabble-online-simulation
mkdir -p $out/objects $out/app $out/logs
cd $out
ln -sfn ${here:h:h} project  # only relative paths from here on: the real ones may contain spaces
ln -sfn project/data data    # the program looks for the dictionary beside itself

build() {
    if [[ -x simulation && -z $(find -L project/tools/online-simulation project/QuackleScrabble project/libquackle -type f -newer simulation) ]]; then
        return
    fi
    print "Building ..."
    rm -f simulation app/*

    # The app has one bridge, but here every device needs its own. They share the dictionary,
    # which Quackle keeps in one global object.
    perl -0pe '
        BEGIN { $changed = "QuackleBridge.mm has changed, and run.sh must be adapted to it.\n" }
        s/    Quackle::DataManager _dataManager;\n//             or die $changed;
        s/    BOOL _initialized;\n//                             or die $changed;
        s/        _initialized = NO;\n//                         or die $changed;
        s/dispatch_once\(&onceToken, \^(\{.*?\n    \})\);/$1/s   or die $changed;
        s/\@interface QuackleBridge \(\) \{/static Quackle::DataManager _dataManager;\nstatic BOOL _initialized = NO;\n$&/ or die $changed;
    ' project/QuackleScrabble/Bridge/QuackleBridge.mm > bridge.new
    if cmp -s bridge.new bridge.mm; then rm bridge.new; else mv bridge.new bridge.mm; fi

    local source object objects=() target=$(uname -m)-apple-macos14.0
    local flags=(-target $target -std=c++17 -O2 -w -Qunused-arguments -fobjc-arc
        -DQUACKLE_DATAMANAGER_ACCESS=1 -Iproject/libquackle -Iproject/QuackleScrabble/Bridge)
    for source in project/libquackle/*.cpp bridge.mm; objects+=(objects/${source:t:r}.o)
    for source in project/libquackle/*.cpp bridge.mm; do
        object=objects/${source:t:r}.o
        if [[ ! -f $object || -n $(find -L $source project/libquackle/*.h project/QuackleScrabble/Bridge/*.h -newer $object) ]]; then
            print $source $object
        fi
    done | xargs -n 2 -P 6 sh -c "nice clang++ $flags -c \$0 -o \$1"

    # All of the app except its start. GameKit comes from the simulation, which also has to know
    # the two accounts.
    for source in project/QuackleScrabble/**/*.swift; do
        if [[ ${source:t} != QuackleScrabbleApp.swift ]]; then
            sed -e '/^import GameKit$/d' -e 's/^private enum FamilyMultiplayer /enum FamilyMultiplayer /' $source > app/${source:t}
        fi
    done
    nice swiftc -swift-version 5 -Onone -suppress-warnings -target $target \
        -import-objc-header project/QuackleScrabble-Bridging-Header.h -Iproject/QuackleScrabble/Bridge \
        app/*.swift project/tools/online-simulation/*.swift $objects -lc++ -o simulation
}

build
case ${1:-all} in
    list)
        ./simulation list | column -t -s $'\t'
        exit ;;
    all)
        seed=$RANDOM
        runs=(${(f)"$(./simulation list | cut -f 1)"} "random "{$seed..$((seed + 5))}) ;;
    random)
        runs=("random "{$2..$(($2 + ${3:-1} - 1))}) ;;
    *)
        runs=("$@") ;;
esac

# Each run is a process of its own. If too many of them ran at the same time, they would slow each
# other down, and the simulated time would no longer be right.
printf '%s\n' $runs | xargs -P $(($(sysctl -n hw.ncpu) / 2)) -I{} zsh -c '
    log=logs/${1// /-}.log
    nice perl -e "alarm 240; exec @ARGV" ./simulation ${=1} > $log 2>&1
    case $? in
        0)   print "ok      $1" ;;
        1)   print "FAILED  $1\n$(grep -F "  FAILED  " $log)" ;;
        142) print "FAILED  $1: not finished after four minutes" ;;
        *)   print "FAILED  $1: the program has crashed or could not start\n$(tail -3 $log)" ;;
    esac
' - {} | tee logs/summary.txt

failed=$(grep -c "^FAILED" logs/summary.txt || true)
print "$(grep -c "^ok" logs/summary.txt || true) of $#runs passed. Logs: $out/logs"
exit $((failed > 0))

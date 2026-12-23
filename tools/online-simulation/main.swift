import Foundation

// usage: simulation list | <scenario> | random <seed>
// Prints a log. Exits with 0 if all checks have passed, and with 1 if not.

@MainActor func start(_ arguments: [String]) async {
    collectScenarios()
    if arguments == ["list"] {
        for scenario in scenarios { Swift.print("\(scenario.name)\t\(scenario.about)") }
        exit(0)
    }

    Task { while true { await wait(4); server.synchronizeICloud() } }
    if arguments.count == 2, arguments[0] == "random", let seed = UInt64(arguments[1]) {
        await randomGames(seed: seed)
    } else if let scenario = scenarios.first(where: { [$0.name] == arguments }) {
        log("\(scenario.name): \(scenario.about)")
        await scenario.body()
        await wait(1)
    } else {
        check(false, "there is a scenario with the name \(arguments.joined(separator: " "))")
    }

    if !failures.isEmpty {
        for app in server.apps where !app.launch.isClosed { log(app.summary) }
        for device in server.devices { log("Messages on \(device.name): \(device.messages)") }
        for match in server.matches { log(match.summary) }
    }
    exit(failures.isEmpty ? 0 : 1)
}

setvbuf(stdout, nil, _IOLBF, 0)
Task { await start(Array(CommandLine.arguments.dropFirst())) }
RunLoop.main.run()

import Foundation

// What the app uses of the system, for several devices in one process: the clock, `print`,
// UserDefaults and iCloud's key-value store. They have the names of the real ones, and inside
// this program the compiler prefers them. So the app's code uses them as it is, and nothing real
// is touched.

// MARK: - Devices

/// A device of one of the players.
final class SimulatedDevice: @unchecked Sendable {
    let name: String
    let playerID: String
    let defaults = UserDefaults()
    let keyValueStore = NSUbiquitousKeyValueStore()
    var isOffline = false
    /// The messages that the player has been shown on this device.
    var messages: [String] = []

    init(_ name: String, playerID: String) {
        self.name = name
        self.playerID = playerID
    }
}

/// One launch of the app on a device. Once it is closed, whatever still runs of it has no effect.
final class AppLaunch: @unchecked Sendable {
    let device: SimulatedDevice
    let localPlayer: GKLocalPlayer
    var isClosed = false

    init(on device: SimulatedDevice) {
        self.device = device
        localPlayer = GKLocalPlayer(device.playerID)
    }
}

/// The launch whose code is running. A Task passes it on to the tasks that it starts.
enum Current {
    @TaskLocal static var launch: AppLaunch!
    static var isClosed: Bool { launch?.isClosed ?? false }
}

// MARK: - The clock

/// The time runs faster than in reality. The app reads it with `Date()` and waits with
/// `Task.sleep(nanoseconds:)`; anything else would need a stand-in here, too.
enum SimulatedClock {
    nonisolated(unsafe) static var speed = 20.0 {
        willSet { (simulatedStart, realStart) = (now, real) }
    }
    nonisolated(unsafe) private static var simulatedStart = real
    nonisolated(unsafe) private static var realStart = real
    private static let firstMoment = now

    private static var real: TimeInterval { Date.timeIntervalSinceReferenceDate }
    static var now: TimeInterval { simulatedStart + (real - realStart) * speed }
    static var sinceStart: TimeInterval { now - firstMoment }
}

extension Date {
    init() { self.init(timeIntervalSinceReferenceDate: SimulatedClock.now) }
}

extension Task where Success == Never, Failure == Never {
    static func sleep(nanoseconds: UInt64) async throws {
        try await Task.sleep(for: .nanoseconds(Int64(Double(nanoseconds) / SimulatedClock.speed)))
    }
}

/// Waits in the time of the simulation.
func wait(_ seconds: Double) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
}

/// Waits in real time: for what takes as long as it takes, such as the work of the engine.
func pause(_ seconds: Double) async {
    try? await Task.sleep(for: .seconds(seconds))
}

/// Waits until `condition` holds, but at most this long. Returns whether it holds.
@MainActor func until(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
    let end = SimulatedClock.now + seconds
    while SimulatedClock.now < end {
        if condition() { return true }
        await pause(0.005)
    }
    return condition()
}

// MARK: - The log

func log(_ text: String) {
    Swift.print(String(format: "%7.1f  %@", SimulatedClock.sinceStart, text))
}

/// The app's own messages go to the log, with the name of the device.
func print(_ text: String) {
    if text.hasPrefix("[Validate]") { return }
    log("\(Current.launch?.device.name ?? "-")\(Current.isClosed ? " (closed)" : "")  \(text)")
}

// MARK: - UserDefaults

final class UserDefaults: @unchecked Sendable {
    static var standard: UserDefaults { Current.launch.device.defaults }
    private var values: [String: Any] = [:]

    func object(forKey key: String) -> Any? { values[key] }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func set(_ value: Any?, forKey key: String) { if !Current.isClosed { values[key] = value } }
    func removeObject(forKey key: String) { set(nil, forKey: key) }
}

// MARK: - iCloud's key-value store

final class NSUbiquitousKeyValueStore: @unchecked Sendable {
    static var `default`: NSUbiquitousKeyValueStore { Current.launch.device.keyValueStore }
    static let didChangeExternallyNotification = Notification.Name("SimulatedKeyValueStoreDidChange")

    /// Deleted values stay as nil, with the number of the change, so that the deletion spreads too.
    private var values: [String: (value: Any?, change: Int)] = [:]
    nonisolated(unsafe) private static var changes = 0

    var dictionaryRepresentation: [String: Any] { values.compactMapValues(\.value) }
    func data(forKey key: String) -> Data? { values[key]?.value as? Data }
    func string(forKey key: String) -> String? { values[key]?.value as? String }
    func removeObject(forKey key: String) { set(nil, forKey: key) }
    @discardableResult func synchronize() -> Bool { true }

    func set(_ value: Any?, forKey key: String) {
        if Current.isClosed { return }
        Self.changes += 1
        values[key] = (value, Self.changes)
    }

    /// What iCloud does between the devices of one player: the value written last wins.
    static func synchronize(_ stores: [NSUbiquitousKeyValueStore]) {
        for key in Set(stores.flatMap(\.values.keys)) {
            let latest = stores.compactMap { $0.values[key] }.max { $0.change < $1.change }!
            for store in stores where store.values[key]?.change != latest.change {
                store.values[key] = latest
                DispatchQueue.global().async {
                    NotificationCenter.default.post(name: didChangeExternallyNotification, object: store)
                }
            }
        }
    }
}

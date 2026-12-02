import Foundation

/// History's route reads: a few at a time, each answer kept except a failure.
///
/// Until 2026-12-02 every History card read its route at the same moment, and the model kept the
/// first answer for the life of the app. On the owner's phone most cards then said "Route sample
/// existed but returned zero valid locations", for runs whose routes the export, reading the same
/// workouts through the same `WorkoutRouteExporter` that day, read in full. Why HealthKit returned
/// nothing is not known (**not measured:** that so many reads at once is the cause). What is known
/// is that the failure stuck: nothing read the run again until the app was quit.
///
/// Now at most `limit` reads run at once, a failure is logged and forgotten so the next time the
/// card appears reads again, and a route or a "no route recorded" is kept, since a saved workout's
/// route never changes. `RouteLoaderTests` lists every way this can go wrong.
@MainActor
final class RouteLoader {
    typealias Read = @MainActor (UUID, DateInterval?) async -> RouteLoad

    private let limit: Int
    private let read: Read
    private let log: @MainActor (String) -> Void
    private var known: [UUID: RouteLoad] = [:]
    private var reading = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// - Parameter log: where a failed read is recorded; called once per failure.
    init(limit: Int, read: @escaping Read, log: @escaping @MainActor (String) -> Void) {
        precondition(limit > 0, "RouteLoader needs room for at least one read")
        self.limit = limit
        self.read = read
        self.log = log
    }

    /// Answers the fixture's routes without reading anything (`HistoryFixture`).
    func seed(_ routes: [UUID: RouteLoad]) {
        known.merge(routes) { _, seeded in seeded }
    }

    func route(for run: UUID, within window: DateInterval?) async -> RouteLoad {
        if let answer = known[run] { return answer }
        await takeTurn()
        defer { endTurn() }
        // Another card may have read this run while this one waited.
        if let answer = known[run] { return answer }
        let answer = await read(run, window)
        switch answer {
        case .points, .noRoute:
            known[run] = answer
        case .failed(let reason):
            log("Route read failed for workout \(run.uuidString) with \(reading) read(s) running "
                + "and \(waiting.count) waiting: \(reason)")
        }
        return answer
    }

    private func takeTurn() async {
        if reading < limit {
            reading += 1
            return
        }
        // The finishing read hands its place straight to this one, so `reading` never dips.
        await withCheckedContinuation { waiting.append($0) }
    }

    private func endTurn() {
        if waiting.isEmpty {
            reading -= 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}

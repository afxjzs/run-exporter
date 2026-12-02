import XCTest
import CoreLocation
@testable import RunExporter

/// History's route reads (`RouteLoader`).
///
/// The bug this exists for (2026-12-02, on the owner's phone): most History cards said "Route
/// sample existed but returned zero valid locations" for runs whose routes the export, reading the
/// same workouts through the same reader on the same phone that day, read in full. Every card
/// asked for its route at once, and History kept the first answer for the life of the app, a
/// failure included, so one bad read stuck to the card until the app was quit.
///
/// Ways it can fail, each a test below:
/// 1. A failed read is kept, and the run is never read again until the app is quit.
/// 2. Every card's read runs at the same moment.
/// 3. A read waiting for its turn is never started, and its card spins forever.
/// 4. A route already read is read again each time its card appears.
/// 5. A run that recorded no route is read again each time, as if that answer were a failure.
/// 6. A failed read leaves no trace anywhere but the card.
@MainActor
final class RouteLoaderTests: XCTestCase {

    private let point = CLLocationCoordinate2D(latitude: 40.7794, longitude: -73.9632)

    // 1
    func testAFailedReadIsReadAgainNextTime() async {
        let reader = FakeReader(answers: [.failed("zero valid locations"), .points([point])])
        let loader = RouteLoader(limit: 2, read: reader.read, log: { _ in })
        let run = UUID()

        guard case .failed = await loader.route(for: run, within: nil) else {
            return XCTFail("The first read should fail")
        }
        guard case .points = await loader.route(for: run, within: nil) else {
            return XCTFail("The second ask should read again and get the route")
        }
        XCTAssertEqual(reader.reads, 2)
    }

    // 2, 3
    func testNoMoreThanTheLimitReadAtOnceAndEveryReadFinishes() async {
        let reader = FakeReader(answers: Array(repeating: .points([point]), count: 12), pause: true)
        let loader = RouteLoader(limit: 2, read: reader.read, log: { _ in })

        let results = await withTaskGroup(of: RouteLoad.self) { group in
            for _ in 0..<12 {
                group.addTask { await loader.route(for: UUID(), within: nil) }
            }
            var all: [RouteLoad] = []
            for await result in group { all.append(result) }
            return all
        }

        XCTAssertEqual(results.count, 12)
        XCTAssertEqual(reader.reads, 12)
        XCTAssertLessThanOrEqual(reader.mostAtOnce, 2)
        XCTAssertGreaterThan(reader.mostAtOnce, 0)
    }

    // 4, 5
    func testARouteOrNoRouteIsReadOnlyOnce() async {
        let reader = FakeReader(answers: [.points([point]), .noRoute])
        let loader = RouteLoader(limit: 2, read: reader.read, log: { _ in })
        let withRoute = UUID()
        let withoutRoute = UUID()

        _ = await loader.route(for: withRoute, within: nil)
        _ = await loader.route(for: withoutRoute, within: nil)
        _ = await loader.route(for: withRoute, within: nil)
        guard case .noRoute = await loader.route(for: withoutRoute, within: nil) else {
            return XCTFail("A run with no route should still say so")
        }
        XCTAssertEqual(reader.reads, 2)
    }

    // 6
    func testAFailedReadIsLogged() async {
        var logged: [String] = []
        let reader = FakeReader(answers: [.failed("zero valid locations")])
        let loader = RouteLoader(limit: 2, read: reader.read, log: { logged.append($0) })
        let run = UUID()

        _ = await loader.route(for: run, within: nil)

        XCTAssertEqual(logged.count, 1)
        XCTAssertTrue(logged.first?.contains(run.uuidString) == true,
                      "The line should say which run: \(logged)")
    }
}

/// Stands in for HealthKit: hands out its answers in order and counts how many reads overlap.
@MainActor
private final class FakeReader {
    private var answers: [RouteLoad]
    private let pause: Bool
    private(set) var reads = 0
    private(set) var mostAtOnce = 0
    private var atOnce = 0

    init(answers: [RouteLoad], pause: Bool = false) {
        self.answers = answers
        self.pause = pause
    }

    func read(_ run: UUID, _ window: DateInterval?) async -> RouteLoad {
        reads += 1
        atOnce += 1
        mostAtOnce = max(mostAtOnce, atOnce)
        // Gives the other reads a chance to start while this one is "reading".
        if pause { for _ in 0..<5 { await Task.yield() } }
        atOnce -= 1
        return answers.isEmpty ? .failed("no answer left") : answers.removeFirst()
    }
}

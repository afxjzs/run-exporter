import XCTest
import CoreLocation
@testable import RunExporter

/// When the Watch starts recording its GPS route, and what the phone is told about it
/// (`WatchRouteStart`, `WatchRouteState`).
///
/// The bug this exists for (found 2026-12-02 on a real run): the Watch app had reinstalled itself with the
/// phone's build earlier, which reset its location permission. The run started with "no
/// GPS: location permission not asked yet"; the permission sheet appeared on the Watch's screen and
/// was allowed during the run; the app logged the new permission and never started GPS. The
/// run saved with no route, and the phone, which is told nothing about the Watch's GPS, showed
/// nothing wrong the whole run.
///
/// Ways it can fail, each a test below:
/// 1. Location allowed during a run does not start GPS (the run found 2026-12-02).
/// 2. Location allowed with no run going starts GPS anyway.
/// 3. A run already recording starts a second route.
/// 4. A run whose Workout Routes Health access is off starts GPS once location is allowed, with
///    nowhere to save the points.
/// 5. Location denied, or still unanswered, during a run starts GPS.
/// 6. A status from a Watch built before the field existed fails to decode, or decodes as "GPS fine".
/// 7. A Watch with no GPS shows nothing on the phone.
/// 8. Recording GPS shows a warning on the phone.
final class WatchRouteStateTests: XCTestCase {

    // 1
    func testLocationAllowedDuringARunStartsGPS() {
        XCTAssertTrue(WatchRouteStart.onLocationPermission(.authorizedWhenInUse, isRunning: true,
                                                           routeStarted: false, healthAllowsRoute: true))
    }

    // 2
    func testLocationAllowedWithNoRunStartsNothing() {
        XCTAssertFalse(WatchRouteStart.onLocationPermission(.authorizedWhenInUse, isRunning: false,
                                                            routeStarted: false, healthAllowsRoute: true))
    }

    // 3
    func testARouteAlreadyRecordingIsNotStartedAgain() {
        XCTAssertFalse(WatchRouteStart.onLocationPermission(.authorizedAlways, isRunning: true,
                                                            routeStarted: true, healthAllowsRoute: true))
    }

    // 4
    func testWorkoutRoutesOffKeepsGPSOff() {
        XCTAssertFalse(WatchRouteStart.onLocationPermission(.authorizedWhenInUse, isRunning: true,
                                                            routeStarted: false, healthAllowsRoute: false))
    }

    // 5
    func testLocationDeniedOrUnansweredStartsNothing() {
        for status: CLAuthorizationStatus in [.denied, .restricted, .notDetermined] {
            XCTAssertFalse(WatchRouteStart.onLocationPermission(status, isRunning: true,
                                                                routeStarted: false, healthAllowsRoute: true),
                           "status \(status.rawValue)")
        }
    }

    // 6
    func testAStatusFromAnOlderWatchDecodesWithItsGPSUnknown() throws {
        let older = WatchStatus(sentAt: Date(), sessionStartedAt: Date(), heartRate: 120,
                                heartRateSampledAt: Date(), origin: .phone)
        var json = try JSONSerialization.jsonObject(
            with: WatchLinkCodec.encode(.status(older))) as? [String: Any] ?? [:]
        var body = json["body"] as? [String: Any] ?? [:]
        body.removeValue(forKey: "route")
        json["body"] = body
        let data = try JSONSerialization.data(withJSONObject: json)

        guard case let .status(decoded) = try WatchLinkCodec.decode(data) else {
            return XCTFail("Expected a status")
        }
        XCTAssertNil(decoded.route)
        XCTAssertEqual(WatchRouteState.phoneLine(decoded.route)?.isWarning, false,
                       "An older Watch's GPS is unknown, said as such, not as a warning or as fine")
        XCTAssertNotNil(WatchRouteState.phoneLine(decoded.route))
    }

    // 7
    func testNoGPSIsAWarningOnThePhone() {
        let line = WatchRouteState.phoneLine(.off(reason: "location permission not asked yet"))
        XCTAssertEqual(line?.isWarning, true)
        XCTAssertTrue(line?.text.contains("location permission not asked yet") == true, "\(String(describing: line))")
        XCTAssertEqual(WatchRouteState.phoneLine(.refused(reason: "Not authorized"))?.isWarning, true)
    }

    // 8
    func testRecordingGPSShowsNothing() {
        XCTAssertNil(WatchRouteState.phoneLine(.recording))
    }
}

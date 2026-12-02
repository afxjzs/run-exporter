import XCTest
@testable import RunExporter

/// What the Watch reports about its own access, as Settings → Health & GPS access shows it
/// (`WatchAccessReport`).
///
/// The bug behind it (found 2026-12-02 on a real run): the Watch app reinstalled itself with a phone build,
/// its location permission came back unanswered, and the next run saved no route. Every Health
/// answer on both devices read allowed the whole time, so nothing the phone could see looked wrong.
///
/// Ways it can fail, each a test below:
/// 1. Location never answered on the Watch reads as fine (the run found 2026-12-02).
/// 2. Location turned off reads as fine.
/// 3. Workout Routes, or Workouts, turned off for the Watch app reads as fine.
/// 4. The Watch's Health sheet left unanswered reads as fine.
/// 5. A Watch with everything allowed is reported as having a problem.
/// 6. The report does not survive the trip: it fails to encode or decode.
final class WatchAccessReportTests: XCTestCase {

    private func report(request: WatchHealthAccess.Request = .answered,
                        workouts: WatchHealthAccess.Sharing = .authorized,
                        routes: WatchHealthAccess.Sharing = .authorized,
                        location: WatchAccessReport.Location = .whileUsing) -> WatchAccessReport {
        WatchAccessReport(sentAt: Date(timeIntervalSince1970: 1_000_000), build: "1.0 (1)",
                          health: WatchHealthAccess(request: request, workouts: workouts, routes: routes),
                          location: location)
    }

    // 1
    func testLocationNeverAnsweredIsAProblem() {
        XCTAssertEqual(report(location: .notAnswered).problems.count, 1)
    }

    // 2
    func testLocationOffIsAProblem() {
        XCTAssertEqual(report(location: .denied).problems.count, 1)
        XCTAssertEqual(report(location: .restricted).problems.count, 1)
    }

    // 3
    func testWorkoutRoutesOrWorkoutsOffIsAProblem() {
        XCTAssertEqual(report(routes: .denied).problems.count, 1)
        XCTAssertEqual(report(workouts: .denied).problems.count, 1)
    }

    // 4
    func testAnUnansweredHealthSheetIsAProblem() {
        XCTAssertEqual(report(request: .unanswered).problems.count, 1)
    }

    // 5
    func testEverythingAllowedHasNoProblems() {
        XCTAssertEqual(report().problems, [])
        XCTAssertEqual(report(location: .always).problems, [])
    }

    // 6
    func testTheReportSurvivesTheTrip() throws {
        let sent = report(routes: .denied, location: .notAnswered)
        let received = try WatchAccessReport.decode(sent.encoded())
        XCTAssertEqual(received, sent)
    }
}

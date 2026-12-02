import Foundation
import HealthKit
import CoreLocation

/// The Health types the Watch app asks for. One list, used both when asking up front and when
/// checking at launch, so the two cannot drift apart: the first link test stalled when the link
/// asked for a type the probe never had. `workoutRoute` is shared so the GPS route can be saved
/// with the workout.
///
/// The phone asks for `share` too, and both apps read `workoutRoute`. While the phone only read
/// routes and the Watch only wrote them, answering either device's Health sheet re-opened the
/// other's (LEARNINGS.md, "Answering one device's Health sheet re-opens the other's");
/// `PairedHealthRequestTests` holds every type both apps ask about to the same access.
///
/// In `Shared/` so the phone's tests can check the probe against exactly what the Watch asks for.
enum WatchHealthTypes {
    static let share: Set<HKSampleType> = [HKObjectType.workoutType(), HKSeriesType.workoutRoute()]
    static let read: Set<HKObjectType> = [
        HKObjectType.workoutType(),
        HKSeriesType.workoutRoute(),
        HKQuantityType(.heartRate),
        HKQuantityType(.activeEnergyBurned),
        HKQuantityType(.distanceWalkingRunning),
    ]
}

/// What HealthKit says about **each** requested type, one line, for both apps' diagnostic logs.
///
/// Built 2026-10-23 to measure the repeated Health sheets: answering the phone's sheet was followed
/// within seconds by the Watch's Workout Routes reading denied (LEARNINGS.md, "Answering one
/// device's Health sheet re-opens the other's"). The whole-request check says only that *some*
/// type would prompt; this names which.
///
/// Per type it reports `asks` (asking for this type alone would show a sheet), `answered` or
/// `unknown`, from `statusForAuthorizationRequest` — the one per-type answer HealthKit gives for
/// read access, which it otherwise hides. For a type the app writes it adds `write=` with
/// `authorizationStatus(for:)`. A check that throws is reported in its place, never dropped.
///
/// In `Shared/`, compiled into both apps, so the two logs spell every answer the same way.
@MainActor
enum HealthAccessProbe {
    static func describe(store: HKHealthStore,
                         share: Set<HKSampleType>,
                         read: Set<HKObjectType>) async -> String {
        let types = Set(share.map { $0 as HKObjectType }).union(read)
            .sorted { $0.identifier < $1.identifier }
        var parts: [String] = []
        for type in types {
            let sample = type as? HKSampleType
            var shareOne: Set<HKSampleType> = sample.map { share.contains($0) ? [$0] : [] } ?? []
            var readOne: Set<HKObjectType> = read.contains(type) ? [type] : []
            var fields = [shareOne.isEmpty ? "r" : (readOne.isEmpty ? "w" : "w+r")]
            // A route may not be asked about without its workout. HealthKit does not return an error
            // for that: it throws an Objective-C exception (`_throwIfParentTypeNotRequestedForSharing`),
            // which Swift cannot catch, and both apps aborted at launch on 2026-10-23. So a route is
            // checked together with Workouts, and its answer reads "with Workout": if Workout alone
            // says `answered` and this says `asks`, the route is what is unanswered.
            if type == HKSeriesType.workoutRoute() {
                if !shareOne.isEmpty { shareOne.insert(HKObjectType.workoutType()) }
                if !readOne.isEmpty { readOne.insert(HKObjectType.workoutType()) }
                fields.append("with Workout")
            }
            do {
                switch try await store.statusForAuthorizationRequest(toShare: shareOne, read: readOne) {
                case .shouldRequest: fields.append("asks")
                case .unnecessary: fields.append("answered")
                case .unknown: fields.append("unknown")
                @unknown default: fields.append("unrecognized request status")
                }
            } catch {
                fields.append("check failed: \(error.localizedDescription)")
            }
            if let sample, share.contains(sample) {
                switch store.authorizationStatus(for: sample) {
                case .sharingAuthorized: fields.append("write=authorized")
                case .sharingDenied: fields.append("write=denied")
                case .notDetermined: fields.append("write=notDetermined")
                @unknown default: fields.append("write=unrecognized")
                }
            }
            parts.append("\(shortName(type)) \(fields.joined(separator: " "))")
        }
        return parts.joined(separator: "; ")
    }

    /// `HKQuantityTypeIdentifierHeartRate` → `HeartRate`, `HKWorkoutRouteTypeIdentifier` →
    /// `WorkoutRoute`. Unknown shapes pass through whole rather than being guessed at.
    static func shortName(_ type: HKObjectType) -> String {
        let id = type.identifier
        for prefix in ["HKQuantityTypeIdentifier", "HKCategoryTypeIdentifier"] where id.hasPrefix(prefix) {
            return String(id.dropFirst(prefix.count))
        }
        if id.hasPrefix("HK"), id.hasSuffix("TypeIdentifier") {
            return String(id.dropFirst(2).dropLast("TypeIdentifier".count))
        }
        return id
    }
}

/// The Watch's Health access, as the two separate questions HealthKit answers.
///
/// `request` is `statusForAuthorizationRequest`: **will a sheet appear if we ask?** Its
/// `unnecessary` means the sheet has been answered — not that every toggle on it was turned on.
/// The sharing fields are `authorizationStatus(for:)`: **may this app write this type?** The launch
/// check used to read only the first and log it as "granted". On the first run after a Watch
/// reinstall it said granted, and HealthKit then refused every GPS batch for the whole run.
///
/// Read access is not here because HealthKit never reveals it: an app cannot learn whether it may
/// read heart rate, only whether it may write. That is a privacy rule, not an omission.
///
/// In `Shared/` so the phone's test target can reach it; only the watch calls it.
struct WatchHealthAccess: Equatable, Codable, Sendable {
    enum Request: String, Equatable, Codable, Sendable { case unanswered, answered, unknown }
    enum Sharing: String, Equatable, Codable, Sendable { case notDetermined, denied, authorized }

    var request: Request
    /// `HKObjectType.workoutType()`. Without it nothing the run records can be saved.
    var workouts: Sharing
    /// `HKSeriesType.workoutRoute()`. Without it the run records everything but its GPS route.
    var routes: Sharing

    enum LaunchDecision: Equatable {
        /// Show the Health sheet, then decide again — with `canShowSheet: false`, so a dismissed
        /// sheet stops the launch instead of asking in a loop.
        case ask
        case start
        /// Record the workout without a route builder, saying why before the run.
        case startWithoutRoute(reason: String)
        case stop(String)
    }

    /// A sheet can only appear while the app is on screen, so every time it comes on screen with
    /// the request unanswered is a chance to ask — not just the first time the process starts.
    var shouldAskOnScreen: Bool { request == .unanswered }

    /// What a launch from the phone should do.
    ///
    /// - Parameter canShowSheet: the Watch app is on screen. A phone launch can arrive with the
    ///   screen off, where a sheet has nowhere to appear.
    func launchDecision(canShowSheet: Bool) -> LaunchDecision {
        switch request {
        case .unknown:
            return .stop("HealthKit could not say whether access has been granted.")
        case .unanswered:
            if canShowSheet { return .ask }
            return .stop("Health access not granted yet. Open RunExporterWatch, allow Health access, "
                         + "then start again from the phone.")
        case .answered:
            break
        }
        // Once the sheet is answered, HealthKit does not show it again for these types until
        // something resets the answer — measured: an install did, and the sheet came back offering
        // routes again. Until then a type left off can only be turned on in Settings, so the fix
        // is named, not asked for.
        guard workouts == .authorized else {
            return .stop("RunExporterWatch may not save workouts. Turn on Workouts in the Watch's "
                         + "Settings → Health → Apps → RunExporterWatch, then start again from the phone.")
        }
        guard routes == .authorized else {
            return .startWithoutRoute(reason: "Workout Routes is off for RunExporterWatch. Turn it on in "
                                      + "the Watch's Settings → Health → Apps → RunExporterWatch.")
        }
        return .start
    }

    /// One line for the event log, with every answer — not one status presented as all of them.
    var logLine: String {
        "Health access: sheet \(request), workouts \(workouts), routes \(routes)"
    }
}

/// What happened to a run's GPS route, counted as it is recorded.
///
/// Every failed batch used to log its own line: one a second, 95% of everything the Watch logged
/// on the run that found it. The first refusal says what went wrong; the rest are a count, given at
/// the save.
struct RouteTally: Equatable {
    private(set) var pointsInserted = 0
    private(set) var refusedBatches = 0
    private(set) var firstRefusal: String?

    enum Result: Equatable {
        /// Every batch HealthKit was given, it stored.
        case complete
        /// Some points stored, some batches refused: a route with holes in it.
        case incomplete
        /// Nothing stored — refused, no GPS fix, or no route builder. Still saved, without a route.
        case none
    }

    mutating func recordInserted(_ count: Int) { pointsInserted += count }

    /// Counts a refused batch. Returns the message only the first time, for the log.
    mutating func recordRefusal(_ message: String) -> String? {
        refusedBatches += 1
        guard firstRefusal == nil else { return nil }
        firstRefusal = message
        return message
    }

    var result: Result {
        if pointsInserted == 0 { return .none }
        return refusedBatches > 0 ? .incomplete : .complete
    }
}

/// The Watch's GPS route during a run, sent to the phone in every `WatchStatus`.
///
/// Until 2026-12-02 only the Watch's own screen said anything about GPS. A real run, found that day,
/// started with the Watch's location permission reset by a reinstall and saved no route, while the
/// phone, the screen the runner looks at, showed nothing wrong. `WatchRouteStateTests`.
enum WatchRouteState: Codable, Equatable, Sendable {
    /// At least one batch of points has been stored.
    case recording
    /// GPS is on and nothing has been stored yet: normal for the first seconds of a run.
    case waiting
    /// This run is recording no route, and why.
    case off(reason: String)
    /// GPS is on and HealthKit is refusing its points.
    case refused(reason: String)

    struct PhoneLine: Equatable {
        var text: String
        var isWarning: Bool
    }

    /// What the phone's run screen says about the Watch's GPS; nil when there is nothing to say.
    /// A nil state comes from a Watch built before it reported one: said as unknown, never as fine.
    static func phoneLine(_ state: WatchRouteState?) -> PhoneLine? {
        guard let state else {
            return PhoneLine(text: "Watch GPS not reported · update the Watch app", isWarning: false)
        }
        switch state {
        case .recording:
            return nil
        case .waiting:
            return PhoneLine(text: "Watch GPS: waiting for a fix", isWarning: false)
        case .off(let reason):
            return PhoneLine(text: "No GPS route on the Watch: \(reason)", isWarning: true)
        case .refused(let reason):
            return PhoneLine(text: "The Watch's GPS points are being refused: \(reason)", isWarning: true)
        }
    }
}

/// What the Watch app may do, as it last checked, sent to the phone for Settings → Health & GPS
/// access.
///
/// Until 2026-12-02 the Watch's answers were in its own log only. On a real run, found that day, its location
/// permission had come back unanswered after a reinstall, the run saved no route, and every
/// answer the phone could see read allowed. Sent over `WCSession.transferUserInfo`
/// (`WatchAccessTransfer`), which the system queues and delivers with no run going.
/// `WatchAccessReportTests`.
struct WatchAccessReport: Codable, Equatable, Sendable {
    enum Location: String, Codable, Equatable, Sendable {
        case notAnswered, denied, restricted, whileUsing, always, unknown

        init(_ status: CLAuthorizationStatus) {
            switch status {
            case .notDetermined: self = .notAnswered
            case .denied: self = .denied
            case .restricted: self = .restricted
            case .authorizedWhenInUse: self = .whileUsing
            case .authorizedAlways: self = .always
            @unknown default: self = .unknown
            }
        }

        var words: String {
            switch self {
            case .notAnswered: return "not answered"
            case .denied: return "off"
            case .restricted: return "restricted"
            case .whileUsing: return "allowed while using"
            case .always: return "allowed"
            case .unknown: return "unknown"
            }
        }
    }

    /// Watch clock.
    var sentAt: Date
    var build: String
    var health: WatchHealthAccess
    var location: Location

    /// Each thing that stops a run recording what it should, with how to fix it. Empty when the
    /// Watch may record and save everything.
    var problems: [String] {
        var found: [String] = []
        switch health.launchDecision(canShowSheet: false) {
        case .start: break
        case .startWithoutRoute(let reason), .stop(let reason): found.append(reason)
        case .ask: found.append("The Watch's Health sheet is unanswered. Open RunExporter on the Watch.")
        }
        switch location {
        case .whileUsing, .always:
            break
        case .notAnswered:
            found.append("Location isn't allowed on the Watch yet, so runs record no GPS route. Open "
                         + "RunExporter on the Watch and allow location.")
        case .denied, .restricted:
            found.append("Location is off for RunExporter on the Watch, so runs record no GPS route. "
                         + "Turn it on in the Watch's Settings → Privacy & Security → Location Services.")
        case .unknown:
            found.append("The Watch reported a location permission this build does not know.")
        }
        return found
    }

    func encoded() throws -> Data { try JSONEncoder().encode(self) }
    static func decode(_ data: Data) throws -> WatchAccessReport {
        try JSONDecoder().decode(WatchAccessReport.self, from: data)
    }
}

/// Whether a change in the Watch's location permission should start the route now.
///
/// A real run found 2026-12-02: location was allowed during the run, and the app only logged it.
enum WatchRouteStart {
    /// - Parameters:
    ///   - routeStarted: GPS is already on for this run; a second route would split its points.
    ///   - healthAllowsRoute: the run's launch found Workout Routes allowed. Without it there is
    ///     nowhere to save the points, so GPS stays off whatever location says.
    static func onLocationPermission(_ status: CLAuthorizationStatus, isRunning: Bool,
                                     routeStarted: Bool, healthAllowsRoute: Bool) -> Bool {
        guard isRunning, !routeStarted, healthAllowsRoute else { return false }
        switch status {
        case .authorizedWhenInUse, .authorizedAlways: return true
        case .notDetermined, .denied, .restricted: return false
        @unknown default: return false
        }
    }
}

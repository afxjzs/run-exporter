import Foundation
import HealthKit
import Observation
import WatchConnectivity

/// The phone's end of the watch link (plan of record in `docs/WATCHOS_RECORDER_PLAN.md`).
///
/// For a run, the run screen's Start calls `beginRun`: this launches the watch app with
/// `HKHealthStore.startWatchApp(toHandle:)`, receives its mirrored session, sends each phase as a
/// `PhaseAnchor`, and at the end asks the watch to save (`finishRun`) or discard (`abandonRun`). A
/// launch that fails or times out leaves the run phone-only, reported through `runConnection`.
/// (The Settings link test screen that step 1 used was removed in the 2026-09-29 clean-out.)
///
/// Every step is written to `watch-link-phone.log` timestamped on **this phone's clock**, and only
/// phone timestamps are ever subtracted from each other. Two devices' clocks are not one clock,
/// and a latency computed across them would be a guess.
@MainActor
@Observable
final class WatchLink: NSObject {

    private(set) var latestStatus: WatchStatus?
    /// Phone clock. When `latestStatus` arrived, so the run screen can tell a live heart rate from
    /// an old one (`LiveHeartRate.onPhone`).
    private(set) var latestStatusReceivedAt: Date?
    /// True while the watch may be showing the wrong phase: the latest phase message failed to send.
    /// Cleared when a resend gets through. Measured on the first real outdoor run: one
    /// "Remote device is unreachable" left the watch on WALK through a whole run leg, with nothing
    /// on the phone saying so.
    private(set) var phaseUnsent = false
    /// Round trips measured on the phone's clock, most recent last.
    ///
    /// Not observed: nothing outside this type reads it — the link-test screen removed in the
    /// 2026-09-29 clean-out was its only display, and `LatencyEstimate.oneWay` takes it as an
    /// argument. Left observable it invalidated the run screen on every pong, to refresh a number
    /// nothing draws.
    @ObservationIgnored private var roundTrips: [TimeInterval] = []
    /// Set when a diagnostic file cannot be written. Shown on the run screen, never swallowed —
    /// those files are how a failed Watch run gets diagnosed afterwards.
    private(set) var fileError: String?

    /// What the Watch app last said it may do, and when it arrived (phone clock); nil until a Watch
    /// app new enough to send one has. Kept across launches: it arrives whenever the Watch checks,
    /// usually not while Settings is open.
    private(set) var watchAccess: ReceivedWatchAccess?
    /// Why a stored or received report could not be read; shown beside it, never dropped.
    private(set) var watchAccessProblem: String?

    struct ReceivedWatchAccess: Codable, Equatable {
        var report: WatchAccessReport
        var receivedAt: Date
    }

    @ObservationIgnored private static let watchAccessKey = "watchAccessReport"

    /// Both pulled with `devicectl device copy from … --source Documents/<name>`.
    @ObservationIgnored private let phoneLogFile = DiagnosticLogFile.inDocuments(named: "watch-link-phone.log")
    @ObservationIgnored private let watchLogFile = DiagnosticLogFile.inDocuments(named: "watch-events.log")

    @ObservationIgnored private let store = HKHealthStore()
    @ObservationIgnored private var mirroredSession: HKWorkoutSession?
    @ObservationIgnored private var launchTappedAt: Date?
    @ObservationIgnored private var pendingPings: [UUID: Date] = [:]
    @ObservationIgnored private lazy var bridge = PhoneSessionBridge(owner: self)
    @ObservationIgnored private lazy var connectivityBridge = PhoneConnectivityBridge(owner: self)

    override init() {
        super.init()
        if let stored = UserDefaults.standard.data(forKey: Self.watchAccessKey) {
            do {
                watchAccess = try JSONDecoder().decode(ReceivedWatchAccess.self, from: stored)
            } catch {
                watchAccessProblem = "The Watch's last access report could not be read: \(error.localizedDescription)"
            }
        }
        // WatchConnectivity carries the watch's event log here (see `WatchLogTransfer`). Activated
        // at launch because queued transfers are delivered to an activated session.
        if WCSession.isSupported() {
            WCSession.default.delegate = connectivityBridge
            WCSession.default.activate()
        } else {
            log("WatchConnectivity is not supported; the watch's log cannot arrive", isError: true)
        }
        // HealthKit's header: assign this "promptly after your app is launched". The system may
        // launch this app in the background purely to deliver a mirrored session, and a handler
        // installed later — say, when a screen appears — would miss it.
        store.workoutSessionMirroringStartHandler = { [weak self] session in
            Task { @MainActor [weak self] in self?.attach(session) }
        }
    }

    var isConnected: Bool { mirroredSession != nil }

    // MARK: - A real run (watch plan step 2)

    /// The watch as the run screen sees it.
    enum RunConnection: Equatable {
        /// No run is using the watch.
        case off
        case connecting
        case connected
        /// The launch failed or timed out. The run carries on phone-only; the screen offers Try again.
        case failed(String)
        /// Was connected, and the link dropped.
        case disconnected(String)
    }

    private(set) var runConnection: RunConnection = .off

    /// The stop the last run owes the Watch, and whether it was delivered (`WatchStop`). Delivered
    /// means it reached the Watch's session, not that the Watch saved: the phone cannot see that.
    private(set) var stop = WatchStop()
    /// Whether a Watch session was connected at any point in the current run. A run that lost the
    /// Watch mid-run still has a Watch workout recording, which must be told to stop.
    @ObservationIgnored private var runReachedWatch = false

    /// How long a launch may take before it is reported as failed. Measured 2026-09-29: the watch
    /// was running and mirrored 1.71 s after the tap, from a killed app. Before this, a launch that
    /// never answered left the test screen stuck with every button disabled.
    static let launchTimeoutSeconds: TimeInterval = 15

    /// Guards against a second launch while one is in flight. Not shown anywhere, so not observed.
    @ObservationIgnored private var isLaunching = false

    /// Builds the anchor for the phase in progress *at the moment it is called*, given the current
    /// latency estimate — so a watch that connects 1.7 s into a phase is sent where the phase is
    /// now, not where it was at the tap. Nil when no run is using the watch, which is also how
    /// `retryRun`, `phaseChanged` and `finishRun` tell there is nothing to talk to.
    @ObservationIgnored private var anchorProvider: ((TimeInterval) -> PhaseAnchor?)?
    /// Counts phase sends, so only the latest one's result sets `phaseUnsent`.
    @ObservationIgnored private var phaseSendNumber = 0
    /// The run's plan activity, so a Try again launches the same workout as the first attempt.
    @ObservationIgnored private var runActivityType: PlannedActivityType = .running
    @ObservationIgnored private var launchTimeout: Task<Void, Never>?
    /// True once the watch's log shows this launch reached its code. See `reportWatchErrorDuringLaunch`.
    @ObservationIgnored private var sawLaunchArriveOnWatch = false

    /// The one-way delay `PhaseClock` subtracts: half the **smallest** round trip (`LatencyEstimate`).
    /// It was the median until 2026-09-29, when the only sample was the connect-time ping at 1.71 s
    /// and the watch subtracted 0.86 s it should not have.
    var oneWayLatencyEstimate: TimeInterval {
        LatencyEstimate.oneWay(fromRoundTrips: roundTrips)
    }

    /// Pings sent when the link connects. The first waits for the fresh channel, so it is never the
    /// estimate on its own; the minimum over several is.
    static let connectPings = 3

    /// Starts the watch's workout for a run. Called from the run screen's Start.
    ///
    /// `activityType` is the plan's, and is kept for Try again: the Watch records exactly this.
    func beginRun(activityType: PlannedActivityType, anchor: @escaping (TimeInterval) -> PhaseAnchor?) {
        runActivityType = activityType
        anchorProvider = anchor
        runReachedWatch = false
        if let undelivered = stop.runStarted() {
            log("The last run's \(Self.describe(undelivered)) never reached the watch; "
                + "that Watch workout may still be recording", isError: true)
        }
        // The last run's final status would otherwise open this run's screen with its heart rate.
        latestStatus = nil
        latestStatusReceivedAt = nil
        log("Run started; connecting to the watch")
        connectForRun()
    }

    /// The run screen's Try again.
    func retryRun() {
        guard anchorProvider != nil else { return }
        log("Try again")
        connectForRun()
    }

    /// The engine's phase changed: send the watch where the run is now.
    func phaseChanged() {
        guard anchorProvider != nil, isConnected else { return }
        sendCurrentPhase()
    }

    /// The run ended normally: the watch saves its workout, tagged with the phone's execution id —
    /// or untagged when there is none, in which case the phone joins it by start time, the same
    /// fallback any untagged workout gets. It used to be discarded instead.
    func finishRun(executionID: UUID?) {
        guard anchorProvider != nil else { return }
        endRun()
        if executionID == nil {
            log("No execution id to tag the watch workout with; it will be saved untagged")
        }
        stopRun(with: .save(executionID: executionID))
    }

    /// The run was abandoned: the watch discards its workout.
    func abandonRun() {
        guard anchorProvider != nil else { return }
        endRun()
        stopRun(with: .discard)
    }

    private func stopRun(with message: WatchStop.Message) {
        if let now = stop.runEnded(message, connected: isConnected, runReachedWatch: runReachedWatch) {
            sendStop(now)
        } else if case .owed = stop.state {
            log("Run ended with the watch not connected; the \(Self.describe(message)) will be sent "
                + "when it reconnects. Until then the Watch may still be recording", isError: true)
        } else {
            // Said, not assumed: this run never reached the Watch, so there is no Watch workout.
            log("Run ended without ever reaching the watch; the watch recorded nothing", isError: true)
        }
    }

    private func sendStop(_ message: WatchStop.Message) {
        let wire: WatchLinkMessage
        switch message {
        case let .save(executionID): wire = .finishWorkout(executionID: executionID)
        case .discard: wire = .endWorkout
        }
        send(wire, describe: "Asked the watch to \(Self.describe(message))") { [weak self] error in
            self?.stop.sendFinished(message, error: error)
        }
    }

    private static func describe(_ message: WatchStop.Message) -> String {
        switch message {
        case .save: return "save the workout"
        case .discard: return "discard the workout"
        }
    }

    private func endRun() {
        anchorProvider = nil
        launchTimeout?.cancel()
        launchTimeout = nil
        runConnection = .off
        phaseUnsent = false
    }

    private func connectForRun() {
        if isConnected {
            runConnection = .connected
            sendCurrentPhase()
            return
        }
        runConnection = .connecting
        sawLaunchArriveOnWatch = false
        launchTimeout?.cancel()
        launchTimeout = Task { [weak self] in
            // Cancellation — the link connected, or the run ended — is the normal way this ends;
            // it is signalled by `isCancelled`, so the sleep's own CancellationError carries nothing.
            try? await Task.sleep(for: .seconds(Self.launchTimeoutSeconds))
            guard !Task.isCancelled, let self, self.runConnection == .connecting else { return }
            // The likely fix is named here because the watch's own reason can arrive too late: on
            // a real run its "Health access not granted yet" reached this phone 35 s after the tap,
            // well after this message. A build that adds a Health type needs that grant, on the
            // watch, once.
            let reason = "The Watch did not respond within \(Int(Self.launchTimeoutSeconds)) s. "
                + "If the Watch app is asking for Health access, allow it there, then try again."
            self.runConnection = .failed(reason)
            self.log(reason, isError: true)
        }
        Task { [weak self] in
            guard let self else { return }
            if let error = await self.launchWatchWorkout(activityType: self.runActivityType),
               self.runConnection == .connecting {
                self.launchTimeout?.cancel()
                self.runConnection = .failed(error)
            }
        }
    }

    private func sendCurrentPhase() {
        guard let anchor = anchorProvider?(oneWayLatencyEstimate) else {
            log("No phase to send to the watch at this moment")
            return
        }
        phaseSendNumber += 1
        let number = phaseSendNumber
        send(.phaseBegan(anchor), describe: "Phase sent: \(anchor.phase.rawValue)"
             + (anchor.isPaused ? " (paused)" : "")) { [weak self] error in
            // Only the latest send decides: an older send finishing late must not clear, or set,
            // the flag for a newer phase.
            guard let self, number == self.phaseSendNumber else { return }
            self.phaseUnsent = error != nil
        }
    }

    // MARK: - Actions

    /// What the phone asks Health for before it starts the Watch.
    nonisolated static let runStartShareTypes: Set<HKSampleType> = [HKObjectType.workoutType()]
    nonisolated static let runStartReadTypes: Set<HKObjectType> = [HKObjectType.workoutType(),
                                                                   HKQuantityType(.heartRate)]

    /// The workout the Watch is asked to record: the plan's activity, outdoors.
    ///
    /// Was a hardcoded `.running` until 2026-09-30, so a Walking plan was saved to Health as an
    /// Outdoor Run with nothing on either screen saying so. The `switch` is exhaustive on purpose:
    /// a new plan activity cannot compile until it is mapped here.
    nonisolated static func workoutConfiguration(for activityType: PlannedActivityType) -> HKWorkoutConfiguration {
        let configuration = HKWorkoutConfiguration()
        switch activityType {
        case .running: configuration.activityType = .running
        case .walking: configuration.activityType = .walking
        }
        configuration.locationType = .outdoor
        return configuration
    }

    /// Asks the watch to start its workout. Returns why it failed, or nil once the request has been
    /// **sent** — `startWatchApp` succeeding says nothing about the watch (docs/WATCH_DEVELOPMENT.md).
    /// Also nil when a launch is already in flight: no second request is made, and the one in flight
    /// reports its own failure through its caller.
    private func launchWatchWorkout(activityType: PlannedActivityType) async -> String? {
        guard !isLaunching else {
            log("A Watch launch is already in progress; waiting on it instead of starting another")
            return nil
        }
        isLaunching = true
        defer { isLaunching = false }

        // The owner approved phone-side write access on 2026-09-25; README's Privacy section says
        // so. Whether startWatchApp strictly needs it is unmeasured — requesting it keeps that
        // question from masquerading as a launch failure.
        do {
            // The UI smoke test, Debug builds only (`UITesting`). The simulator has no Watch, so the
            // launch below fails either way and the run screen reports it.
            if !UITesting.skipsHealthAuthorization {
                if let logProblem = try await HealthAccessLog.request(
                    "Run start (Watch launch)", store: store,
                    share: Self.runStartShareTypes, read: Self.runStartReadTypes) {
                    fileError = logProblem
                }
            }
        } catch {
            let message = "HealthKit authorization failed: \(error.localizedDescription)"
            log(message, isError: true)
            return message
        }

        let configuration = Self.workoutConfiguration(for: activityType)

        let tapped = Date()
        launchTappedAt = tapped
        log("Asked the watch to start (startWatchApp), activity \(activityType.rawValue)")
        do {
            try await store.startWatchApp(toHandle: configuration)
            log("startWatchApp returned success after \(Self.seconds(Date().timeIntervalSince(tapped)))")
            return nil
        } catch {
            let message = "Could not start the Watch: \(error.localizedDescription)"
            log(message, isError: true)
            return message
        }
    }

    private func ping() {
        let id = UUID()
        let sentAt = Date()
        pendingPings[id] = sentAt
        send(.ping(id: id, sentAt: sentAt), describe: "Ping sent")
    }

    /// Dismisses the file-write problem on the run screen. The next failed write sets it again.
    func clearFileError() {
        fileError = nil
    }

    // MARK: - Mirrored session

    private func attach(_ session: HKWorkoutSession) {
        mirroredSession = session
        session.delegate = bridge
        if let launchTappedAt {
            log("Watch session mirrored here, \(Self.seconds(Date().timeIntervalSince(launchTappedAt))) after the tap")
        } else {
            log("Watch session mirrored here (not started by this launch of the app)")
        }
        if let owed = stop.reconnected() {
            log("The last run's stop had not reached the watch; sending it again")
            sendStop(owed)
        }
        guard anchorProvider != nil else { return }
        runReachedWatch = true
        launchTimeout?.cancel()
        launchTimeout = nil
        runConnection = .connected
        // Tell the watch where the run is now, then measure the delay its clock must allow for.
        // Each pong that improves the estimate re-sends the phase (see `received`).
        sendCurrentPhase()
        Task { [weak self] in
            for index in 0..<Self.connectPings {
                if index > 0 {
                    // Spacing only; an early wake-up is harmless, so the sleep's error carries nothing.
                    try? await Task.sleep(for: .seconds(1))
                }
                guard let self, self.isConnected else { return }
                self.ping()
            }
        }
    }

    /// `sent` is told nil when the message reached the watch's session, else why not; a failure is
    /// logged either way.
    private func send(_ message: WatchLinkMessage, describe: String, sent: ((String?) -> Void)? = nil) {
        guard let session = mirroredSession else {
            log("\(describe): not sent, no watch session is connected", isError: true)
            sent?("no watch session is connected")
            return
        }
        let data: Data
        do {
            data = try WatchLinkCodec.encode(message)
        } catch {
            log("Could not encode a message: \(error.localizedDescription)", isError: true)
            sent?("could not encode the message: \(error.localizedDescription)")
            return
        }
        Task {
            do {
                try await session.sendToRemoteWorkoutSession(data: data)
                self.log(describe)
                sent?(nil)
            } catch {
                self.log("\(describe): send failed: \(error.localizedDescription)", isError: true)
                sent?(error.localizedDescription)
            }
        }
    }

    // MARK: - Callbacks, already on the main actor

    fileprivate func received(_ batch: [Data]) {
        let now = Date()
        for data in batch {
            do {
                switch try WatchLinkCodec.decode(data) {
                case let .pong(id, _):
                    guard let sentAt = pendingPings.removeValue(forKey: id) else {
                        log("Pong for a ping this phone has no record of", isError: true)
                        continue
                    }
                    let roundTrip = now.timeIntervalSince(sentAt)
                    let before = oneWayLatencyEstimate
                    roundTrips.append(roundTrip)
                    log("Pong: round trip \(Self.seconds(roundTrip))")
                    // A better estimate is worth sending: the watch re-anchors the phase in progress,
                    // which is not a boundary, so it corrects the countdown and splits nothing.
                    if anchorProvider != nil, isConnected, oneWayLatencyEstimate < before || before == 0 {
                        sendCurrentPhase()
                    }
                case let .status(status):
                    if latestStatus == nil {
                        log("First status from the watch")
                    }
                    // Logged when it changes, so the phone's log says when a run lost or gained GPS.
                    if latestStatus == nil || latestStatus?.route != status.route {
                        log("Watch GPS: \(status.route.map { "\($0)" } ?? "not reported by this Watch build")")
                    }
                    latestStatus = status
                    latestStatusReceivedAt = now
                    // A status arriving proves the link works again: resend where the run is now.
                    if phaseUnsent, anchorProvider != nil, isConnected {
                        log("Resending the phase after a failed send")
                        sendCurrentPhase()
                    }
                case .ping, .endWorkout, .phaseBegan, .finishWorkout:
                    log("The watch sent a message only the phone should send", isError: true)
                }
            } catch {
                log("Could not read a message from the watch: \(error.localizedDescription)", isError: true)
            }
        }
    }

    fileprivate func sessionChanged(to state: HKWorkoutSessionState) {
        log("Watch session is now \(Self.name(for: state))")
        if state == .ended {
            mirroredSession = nil
            if anchorProvider != nil {
                runConnection = .disconnected("The Watch's workout ended.")
            }
        }
    }

    fileprivate func sessionFailed(_ error: Error) {
        log("Watch session failed: \(error.localizedDescription)", isError: true)
    }

    fileprivate func disconnected(_ error: Error?) {
        mirroredSession = nil
        let reason = error.map { "Lost the Watch: \($0.localizedDescription)" } ?? "Lost the Watch."
        if error != nil {
            log(reason, isError: true)
        } else {
            log("Disconnected from the watch")
        }
        if anchorProvider != nil {
            runConnection = .disconnected(reason)
        }
    }

    fileprivate func receivedWatchLog(_ lines: [String]) {
        guard let watchLogFile else {
            fileError = "No Documents folder; the watch's log cannot be saved."
            return
        }
        let receivedAt = Self.stamp(Date())
        for line in lines {
            do {
                try watchLogFile.append("received \(receivedAt) | watch \(line)")
            } catch {
                fileError = "Could not save the watch's log: \(error.localizedDescription)"
            }
            reportWatchErrorDuringLaunch(line)
        }
    }

    /// While a run is waiting for the watch, an error the watch reports is the real reason it has not
    /// connected — say it now. Measured 2026-09-29: the watch's "Health access not granted yet" reached
    /// this phone 2.5 s after the tap, and the screen still waited out the 15 s timeout and then said
    /// only that the watch had not responded.
    ///
    /// The watch's log is a queue, so an old error from an earlier session can arrive during a new
    /// launch. The two clocks cannot be compared to filter it, so order does it instead: the watch
    /// logs `handle(workoutConfiguration) called` first on every phone launch, and only an error
    /// after that line, within this connecting window, is about this launch.
    private func reportWatchErrorDuringLaunch(_ line: String) {
        guard runConnection == .connecting else { return }
        if line.contains(WatchLogMarkers.launchArrived) {
            sawLaunchArriveOnWatch = true
            return
        }
        guard sawLaunchArriveOnWatch,
              let range = line.range(of: WatchLogMarkers.errorPrefix) else { return }
        let reason = "The Watch reported: " + line[range.upperBound...]
        launchTimeout?.cancel()
        launchTimeout = nil
        runConnection = .failed(reason)
        log(reason, isError: true)
    }

    fileprivate func connectivityProblem(_ text: String) {
        log(text, isError: true)
    }

    fileprivate func receivedWatchAccess(_ data: Data) {
        let received: ReceivedWatchAccess
        do {
            received = ReceivedWatchAccess(report: try WatchAccessReport.decode(data), receivedAt: Date())
        } catch {
            watchAccessProblem = "A report from the Watch could not be read: \(error.localizedDescription). "
                + "The Watch and phone apps may be different builds."
            log("Watch access report could not be decoded: \(error.localizedDescription)", isError: true)
            return
        }
        watchAccess = received
        watchAccessProblem = nil
        log("Watch access report: \(received.report.problems.isEmpty ? "no problems" : received.report.problems.joined(separator: " | "))")
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(received), forKey: Self.watchAccessKey)
        } catch {
            watchAccessProblem = "The Watch's report could not be kept for next time: \(error.localizedDescription)"
        }
    }

    // MARK: - Helpers

    private func log(_ text: String, isError: Bool = false) {
        let now = Date()
        guard let phoneLogFile else {
            fileError = "No Documents folder; phone link events are not being saved."
            return
        }
        do {
            try phoneLogFile.append("\(Self.stamp(now))  \(isError ? "ERROR: " : "")\(text)")
        } catch {
            // Shown on screen rather than logged, since the log is what failed.
            fileError = "Could not save phone link events: \(error.localizedDescription)"
        }
    }

    private static func stamp(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
    }

    private static func seconds(_ interval: TimeInterval) -> String {
        String(format: "%.2f s", interval)
    }

    /// Shared with the watch, so both devices' logs spell a state the same way.
    private static func name(for state: HKWorkoutSessionState) -> String {
        WatchLogMarkers.name(for: state)
    }
}

/// Carries WatchConnectivity's callbacks to the main actor. Only the plain values cross — the
/// `[String]` of log lines, an error's text — never the `userInfo` dictionary itself.
private final class PhoneConnectivityBridge: NSObject, WCSessionDelegate {
    nonisolated(unsafe) private weak var owner: WatchLink?

    init(owner: WatchLink) {
        self.owner = owner
    }

    nonisolated func session(_ session: WCSession,
                             activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        let problem: String?
        if let error {
            problem = "Watch log link failed to activate: \(error.localizedDescription)"
        } else if activationState != .activated {
            problem = "Watch log link activation ended in state \(activationState.rawValue)"
        } else {
            problem = nil
        }
        guard let problem else { return }
        Task { @MainActor [weak owner] in owner?.connectivityProblem(problem) }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let report = userInfo[WatchAccessTransfer.key] {
            guard let data = report as? Data else {
                Task { @MainActor [weak owner] in
                    owner?.connectivityProblem("Received a watch access report that is not data")
                }
                return
            }
            Task { @MainActor [weak owner] in owner?.receivedWatchAccess(data) }
            return
        }
        guard let value = userInfo[WatchLogTransfer.key] else {
            let keys = userInfo.keys.sorted().joined(separator: ", ")
            Task { @MainActor [weak owner] in
                owner?.connectivityProblem("Received watch data with unknown keys: \(keys)")
            }
            return
        }
        guard let lines = value as? [String] else {
            Task { @MainActor [weak owner] in
                owner?.connectivityProblem("Received a watch log that is not a list of lines")
            }
            return
        }
        Task { @MainActor [weak owner] in owner?.receivedWatchLog(lines) }
    }

    // Required on iOS: the session goes inactive when the user switches watches. Reactivating is
    // Apple's documented response to `didDeactivate`.
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
}

/// Carries HealthKit's callbacks, which arrive on framework threads, to the main actor. Same
/// pattern as the watch's `WatchSessionBridge`: `owner` is written once in `init`, before HealthKit
/// holds the bridge, and every read hops straight back to the main actor.
private final class PhoneSessionBridge: NSObject, HKWorkoutSessionDelegate {
    nonisolated(unsafe) private weak var owner: WatchLink?

    init(owner: WatchLink) {
        self.owner = owner
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession,
                                    didChangeTo toState: HKWorkoutSessionState,
                                    from fromState: HKWorkoutSessionState,
                                    date: Date) {
        Task { @MainActor [weak owner] in owner?.sessionChanged(to: toState) }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        Task { @MainActor [weak owner] in owner?.sessionFailed(error) }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession,
                                    didReceiveDataFromRemoteWorkoutSession data: [Data]) {
        Task { @MainActor [weak owner] in owner?.received(data) }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession,
                                    didDisconnectFromRemoteDeviceWithError error: Error?) {
        Task { @MainActor [weak owner] in owner?.disconnected(error) }
    }
}

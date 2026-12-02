import Foundation
import HealthKit

/// Everything the iPhone app and the watch app say to each other, carried over the mirrored
/// workout session's data channel (`HKWorkoutSession.sendToRemoteWorkoutSession`).
///
/// Compiled into **both** apps from `Shared/`, so the two ends cannot disagree about the format —
/// only about the version, which is what `WatchLinkCodec.protocolVersion` is for. The watch copy of
/// the app installs minutes after the phone's, so a new phone talking to an old watch is an
/// ordinary state after every install, not an edge case.
///
/// **Division of labour** (docs/WATCHOS_RECORDER_PLAN.md, "Plan of record"): the phone decides,
/// the watch records. Nothing here asks the watch to make a decision.
enum WatchLinkMessage: Equatable, Sendable {
    /// Phone → watch. Answered by `.pong` with the same id; the round trip is the link's latency.
    case ping(id: UUID, sentAt: Date)
    /// Watch → phone. `watchReceivedAt` is the watch's clock, so it is shown but never subtracted
    /// from a phone timestamp — the two clocks are not the same clock.
    case pong(id: UUID, watchReceivedAt: Date)
    /// Watch → phone, periodically, while the watch's session runs.
    case status(WatchStatus)
    /// Phone → watch: end the session and **discard** it — a run abandoned on the phone.
    case endWorkout
    /// Phone → watch: a phase has begun (or its pause state changed). Durations, not clock times —
    /// see `PhaseAnchor` and `PhaseClock`.
    case phaseBegan(PhaseAnchor)
    /// Phone → watch: the run is over. End the session and **save** the workout, tagged with the
    /// phone's execution id so the phone can join to it by id rather than by start time.
    ///
    /// `nil` when the phone recorded no execution (its logger database was unavailable): the watch
    /// saves the workout untagged and the phone joins it by start time instead. Until 2026-09-30
    /// that case discarded the workout, heart rate and route included.
    case finishWorkout(executionID: UUID?)
}

/// A phase as the watch shows it. Separate from the phone's `WorkoutPhase`, which also carries UI
/// states (`idle`, `completed`) that never reach the watch; pause is `PhaseAnchor.isPaused`.
/// An unknown value fails to decode — a newer phone's phase is not silently shown as an older one.
enum WatchPhase: String, Codable, Sendable {
    case countdown, warmup, run, walk, cooldown
}

/// Everything the watch needs to show and date a phase, **in durations measured on the phone**.
///
/// The watch anchors these to its own clock on arrival (`PhaseClock`), so the two devices' clocks
/// are never compared. `sentAt` is the phone's clock and is for diagnosis only: nothing may subtract
/// it from a watch time.
struct PhaseAnchor: Codable, Equatable, Sendable {
    var phase: WatchPhase
    /// 1-based leg or repetition, when the phase has one.
    var legNumber: Int?
    /// Total legs, when the plan knows it; nil for an open-ended plan.
    var legCount: Int?
    /// Seconds into this phase when the message was sent.
    var elapsedAtSend: TimeInterval
    /// Seconds left when sent; **nil means open-ended** — an open-interval leg ends when the runner
    /// ends it, so there is nothing to count down to.
    var remainingAtSend: TimeInterval?
    var isPaused: Bool
    /// The phone's estimate of the one-way message delay: half its smallest ping round trip
    /// (`LatencyEstimate`), 0 if it has none. The watch cannot measure this itself.
    var oneWayLatency: TimeInterval
    /// Phone clock. Diagnostic only.
    var sentAt: Date

    /// Negative durations are a corrupt anchor, and a countdown built on one would be wrong without
    /// looking wrong. `WatchLinkCodec.decode` refuses them.
    var validationError: String? {
        if elapsedAtSend < 0 { return "elapsedAtSend is negative (\(elapsedAtSend))" }
        if let remainingAtSend, remainingAtSend < 0 { return "remainingAtSend is negative (\(remainingAtSend))" }
        if oneWayLatency < 0 { return "oneWayLatency is negative (\(oneWayLatency))" }
        return nil
    }
}

/// Who started the watch's workout session, carried in every status. Only `phone` exists: the
/// watch's own screen never starts a session. A `watch` case was declared and never produced, and
/// was removed in the 2026-09-29 clean-out; an older build never sent it either.
enum WatchWorkoutOrigin: String, Codable, Sendable {
    /// `HKHealthStore.startWatchApp(toHandle:)` on the phone launched the watch app.
    case phone
}

struct WatchStatus: Codable, Equatable, Sendable {
    /// Watch clock.
    var sentAt: Date
    /// Watch clock.
    var sessionStartedAt: Date
    /// Most recent heart rate, beats per minute. Nil until the watch has taken a reading, which
    /// is normal for the first several seconds of a session and is shown as such, not as zero.
    var heartRate: Double?
    /// Watch clock. When `heartRate` was measured — HealthKit's own sample date, not when this
    /// status was sent. Without it a reading the sensor stopped updating is resent every status and
    /// looks live (`LiveHeartRate`). Nil from a watch app built before it existed; synthesized
    /// `Codable` reads a missing optional as nil, so the two builds still talk.
    var heartRateSampledAt: Date?
    var origin: WatchWorkoutOrigin
    /// The Watch's GPS route right now. Nil from a watch app built before it existed (2026-12-02),
    /// read as "not reported", never as recording: a real run found 2026-12-02 lost its whole route while
    /// the phone, told nothing, showed nothing wrong.
    var route: WatchRouteState? = nil
}

/// Whether a live heart rate may be shown as current (aerobic spec §6): a run screen must never
/// show an old reading as if it were live.
///
/// Live heart rate is for the run screens only (aerobic spec, Decisions D3). The export's heart
/// rate comes from HealthKit's saved samples and does not pass through here.
enum LiveHeartRate: Equatable {
    /// No reading yet, which is normal for the first seconds of a session.
    case noReading
    case current(bpm: Double)
    /// The newest reading is older than `maximumAgeSeconds`: the sensor stopped reporting, or the
    /// link went quiet. Shown as unavailable, never as the old number.
    case stale(ageSeconds: TimeInterval)
    /// A reading with no time on it, from a watch app built before `WatchStatus.heartRateSampledAt`.
    /// Its age cannot be judged, so it is not shown as current either.
    case ageUnknown

    /// The oldest a reading may be and still be shown. The watch's heart-rate samples arrive a
    /// median 5 s apart, 99% within 9 s (aerobic spec, D5's measurement), and a status leaves every
    /// 5 s, so a healthy reading reaches the phone at most about 15 s old. 20 s leaves margin for
    /// one late status without letting a dead sensor's number linger.
    static let maximumAgeSeconds: TimeInterval = 20

    /// On the watch, from its own reading: one clock throughout.
    static func onWatch(bpm: Double?, sampledAt: Date?, now: Date) -> LiveHeartRate {
        guard let bpm else { return .noReading }
        guard let sampledAt else { return .ageUnknown }
        return judged(bpm: bpm, ageSeconds: now.timeIntervalSince(sampledAt))
    }

    /// On the phone, from the latest status and when it arrived (`receivedAt`, phone clock).
    ///
    /// The age is two same-clock differences added: reading to send on the watch's clock, then
    /// arrival to now on the phone's. Nothing is subtracted across the two clocks, which are not
    /// one clock. The link's own delay, about 0.1 s, is left out.
    static func onPhone(_ status: WatchStatus?, receivedAt: Date?, now: Date) -> LiveHeartRate {
        guard let status, let receivedAt else { return .noReading }
        let sinceArrival = now.timeIntervalSince(receivedAt)
        guard let bpm = status.heartRate else {
            // No reading yet is normal only while statuses keep coming.
            return sinceArrival > maximumAgeSeconds ? .stale(ageSeconds: sinceArrival) : .noReading
        }
        guard let sampledAt = status.heartRateSampledAt else { return .ageUnknown }
        return judged(bpm: bpm, ageSeconds: status.sentAt.timeIntervalSince(sampledAt) + sinceArrival)
    }

    private static func judged(bpm: Double, ageSeconds: TimeInterval) -> LiveHeartRate {
        ageSeconds > maximumAgeSeconds ? .stale(ageSeconds: ageSeconds) : .current(bpm: bpm)
    }
}

enum WatchLinkError: Error, Equatable, LocalizedError {
    case unsupportedVersion(received: Int, supported: Int)
    case unknownKind(String)
    case invalidValue(String)

    var errorDescription: String? {
        switch self {
        case let .invalidValue(detail):
            return "The other device sent an invalid value: \(detail)."
        case let .unsupportedVersion(received, supported):
            return "The other device sent watch-link version \(received); this app understands up to \(supported). "
                + "Update both apps from the same build."
        case let .unknownKind(kind):
            return "The other device sent a \"\(kind)\" message, which this app does not know. "
                + "The phone and watch apps are probably from different builds."
        }
    }
}

/// Custom HealthKit metadata keys this app writes into the watch's workouts. Shared so the watch
/// (writer) and the phone (reader) cannot spell them differently. Custom keys must not start "HK".
enum WorkoutMetadataKeys {
    /// On the workout: the phone execution it was recorded for, as a UUID string. The phone joins on
    /// it instead of on start time (watch plan step 3).
    static let executionID = "RunExporterExecutionID"
    /// On each `.segment` workout event: the phase that segment was.
    static let phase = "RunExporterPhase"
}

/// Markers the phone reads back out of the watch's forwarded event log, shared for the same reason
/// as `WorkoutMetadataKeys`: the watch writes them and the phone matches them, and nothing else
/// couples the two spellings.
///
/// This was a real exposure rather than a tidy-up. `WatchLink.reportWatchErrorDuringLaunch` exists
/// so a run waiting on the watch shows the watch's *own* reason — measured once arriving 2.5 s after
/// the tap, against a 15 s timeout that would otherwise say only that the watch had not responded.
/// It found that reason by matching two literals that the watch produced independently, with no
/// test on either side. Reword one and the phone goes quiet about watch errors and falls back to
/// the timeout, which is the failure the method was written to prevent. The compiler holds it now.
enum WatchLogMarkers {
    /// Logged by the watch app's `handle(_:)` on every phone-initiated launch, and the first thing
    /// the phone looks for: lines before it belong to an earlier session, since the log is a queue
    /// and the two clocks cannot be compared to sort that out.
    static let launchArrived = "handle(workoutConfiguration) called"
    /// Prefixes every error the watch records. The phone shows what follows it.
    static let errorPrefix = "ERROR: "

    /// A session state in words, for both devices' logs.
    ///
    /// Shared because those two logs get read side by side when a Watch run is diagnosed, and the
    /// phone's `watch-link-phone.log` and the watch's `watch-events.log` are only comparable while
    /// they spell a state the same way. `WatchLink` and `WatchWorkoutController` each held a
    /// private copy of this, byte for byte; the deleted `BackgroundExecutionProbe` held a third, so
    /// the 2026-09-29 clean-out took it from three copies to two rather than to one.
    static func name(for state: HKWorkoutSessionState) -> String {
        switch state {
        case .notStarted: return "not started"
        case .running: return "running"
        case .ended: return "ended"
        case .paused: return "paused"
        case .prepared: return "prepared"
        case .stopped: return "stopped"
        @unknown default: return "unknown (\(state.rawValue))"
        }
    }
}

/// The watch's event log travelling to the phone. Separate from `WatchLinkMessage` because it rides
/// a different channel: `WCSession.transferUserInfo`, which the system queues and delivers even with
/// no workout session running — the mirrored session's channel only exists while one is.
enum WatchLogTransfer {
    /// `userInfo` key; the value is `[String]`, oldest first, each line already timestamped on the
    /// watch's clock.
    static let key = "watchEventLog"
}

/// The Watch's access report travelling to the phone, on the same channel as its log.
enum WatchAccessTransfer {
    /// `userInfo` key; the value is a `WatchAccessReport` as JSON `Data`.
    static let key = "watchAccessReport"
}

/// Wire format: `{"version": 2, "kind": "ping", "body": {…}}`.
enum WatchLinkCodec {
    /// Bump when a message changes meaning or a new kind is added.
    /// 2 (2026-09-29): `phaseBegan`, `finishWorkout`. Version 1 messages still decode.
    ///
    /// **Not** bumped on 2026-09-30, when `finishWorkout`'s execution id became optional. A tagged
    /// finish is byte-for-byte unchanged, and an older watch refuses only the untagged form, loudly,
    /// as a decode error. A bump would make an older watch refuse *every* message from a newer phone,
    /// in the minutes between the two installs that the type's header calls ordinary.
    static let protocolVersion = 2

    static func encode(_ message: WatchLinkMessage) throws -> Data {
        switch message {
        case let .ping(id, sentAt):
            return try envelope("ping", PingBody(id: id, sentAt: sentAt))
        case let .pong(id, watchReceivedAt):
            return try envelope("pong", PongBody(id: id, watchReceivedAt: watchReceivedAt))
        case let .status(status):
            return try envelope("status", status)
        case .endWorkout:
            return try envelope("endWorkout", EmptyBody())
        case let .phaseBegan(anchor):
            return try envelope("phaseBegan", anchor)
        case let .finishWorkout(executionID):
            return try envelope("finishWorkout", FinishBody(executionID: executionID))
        }
    }

    static func decode(_ data: Data) throws -> WatchLinkMessage {
        // The header is read first, from the same bytes — JSON decoding ignores the body key it
        // does not declare — so the body's type can be chosen from the kind.
        let header = try decoder.decode(Header.self, from: data)
        // Checked before the kind: a newer sender may use a kind this build has never heard of,
        // and "update the apps" is the more useful of the two errors.
        guard header.version <= protocolVersion else {
            throw WatchLinkError.unsupportedVersion(received: header.version, supported: protocolVersion)
        }
        switch header.kind {
        case "ping":
            let ping = try body(PingBody.self, from: data)
            return .ping(id: ping.id, sentAt: ping.sentAt)
        case "pong":
            let pong = try body(PongBody.self, from: data)
            return .pong(id: pong.id, watchReceivedAt: pong.watchReceivedAt)
        case "status":
            return .status(try body(WatchStatus.self, from: data))
        case "endWorkout":
            return .endWorkout
        case "phaseBegan":
            let anchor = try body(PhaseAnchor.self, from: data)
            if let problem = anchor.validationError {
                throw WatchLinkError.invalidValue("phaseBegan: \(problem)")
            }
            return .phaseBegan(anchor)
        case "finishWorkout":
            return .finishWorkout(executionID: try body(FinishBody.self, from: data).executionID)
        default:
            throw WatchLinkError.unknownKind(header.kind)
        }
    }

    // MARK: - Wire types

    private struct Header: Decodable {
        var version: Int
        var kind: String
    }

    private struct Envelope<Body: Codable>: Codable {
        var version: Int
        var kind: String
        var body: Body
    }

    private struct PingBody: Codable { var id: UUID; var sentAt: Date }
    private struct PongBody: Codable { var id: UUID; var watchReceivedAt: Date }
    private struct EmptyBody: Codable {}
    /// `executionID` is omitted from the JSON when nil (synthesized `Codable` uses
    /// `encodeIfPresent`), so a tagged body is exactly the version 2 shape.
    private struct FinishBody: Codable { var executionID: UUID? }

    private static func envelope<Body: Codable>(_ kind: String, _ body: Body) throws -> Data {
        try encoder.encode(Envelope(version: protocolVersion, kind: kind, body: body))
    }

    private static func body<Body: Codable>(_ type: Body.Type, from data: Data) throws -> Body {
        try decoder.decode(Envelope<Body>.self, from: data).body
    }

    // `.deferredToDate` writes Date's own stored value — seconds since 2001 as a Double — so a date
    // comes back bit-for-bit. `.secondsSince1970` does not: it adds and removes 978,307,200 s, which
    // costs the low bits, and a test caught a pong that no longer equalled itself. `.iso8601` would
    // drop sub-second precision outright, and the ping round trip is measured in fractions of one.
    // `let`, not `var`: as computed properties these built a fresh coder for every message, and
    // both are stateless once configured.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        return decoder
    }()
}

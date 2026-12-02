import SwiftUI

/// Settings → Health & GPS access: what this phone and the Watch may do, each line from a check made
/// when the screen opens or from the Watch's own latest report, dated.
///
/// Built 2026-12-02 to replace the Export screen's "Health Access Granted", which turned green once
/// the app had asked for access and never checked anything. Two days before, a run lost its whole
/// route to a Watch location permission reset by a reinstall, while everything visible read allowed.
///
/// HealthKit never says whether a type may be *read*, so reads are proved by reading the newest
/// runs. It does say whether a type may be *written*, so that line reports HealthKit's own answer.
struct HealthAccessView: View {
    let logger: RunLoggerModel
    @Environment(WatchLink.self) private var watchLink

    @State private var routeLine: RunLoggerModel.AccessLine?
    @State private var heartRateLine: RunLoggerModel.AccessLine?
    @State private var sharingLine: RunLoggerModel.AccessLine?
    @State private var askResult: RunLoggerModel.AccessLine?
    @State private var asking = false

    var body: some View {
        Form {
            Section {
                lineOrProgress(routeLine)
                lineOrProgress(heartRateLine)
                lineOrProgress(sharingLine)
            } header: {
                Text("This iPhone")
            } footer: {
                Text("Read just now from your newest runs. iOS never tells an app whether it may read "
                     + "Health data, so reading it is the only real check.")
            }

            Section {
                watchSection
            } header: {
                Text("Apple Watch")
            } footer: {
                Text("The Watch reports this itself whenever RunExporter on it checks, so it can be out "
                     + "of date. Open RunExporter on the Watch to send a fresh report.")
            }

            Section {
                Button("Ask for Health access again") {
                    Task { await askAgain() }
                }
                .disabled(asking)
                if let askResult { line(askResult) }
            }
        }
        .navigationTitle("Health & GPS access")
        .navigationBarTitleDisplayMode(.inline)
        .task { await check() }
    }

    @ViewBuilder
    private var watchSection: some View {
        if let problem = watchLink.watchAccessProblem {
            line(RunLoggerModel.AccessLine(text: problem, isProblem: true))
        }
        if let received = watchLink.watchAccess {
            let report = received.report
            if report.problems.isEmpty {
                line(RunLoggerModel.AccessLine(text: "Health: workouts and routes allowed. Location: "
                                               + "\(report.location.words).", isProblem: false))
            } else {
                ForEach(report.problems, id: \.self) { problem in
                    line(RunLoggerModel.AccessLine(text: problem, isProblem: true))
                }
            }
            Text("As of \(Self.received.string(from: received.receivedAt)) · Watch build \(report.build)")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Text("No report from the Watch yet")
            Text("Watch app builds before this one don't send one. Open RunExporter on the Watch.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func lineOrProgress(_ found: RunLoggerModel.AccessLine?) -> some View {
        if let found {
            line(found)
        } else {
            HStack {
                ProgressView()
                Text("Checking…").foregroundStyle(.secondary)
            }
        }
    }

    private func line(_ found: RunLoggerModel.AccessLine) -> some View {
        Label {
            Text(found.text)
        } icon: {
            Image(systemName: found.isProblem ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(found.isProblem ? .orange : .green)
        }
    }

    private func check() async {
        routeLine = nil
        heartRateLine = nil
        sharingLine = logger.workoutSharingLine()
        let reads = await logger.checkHealthReads()
        routeLine = reads.route
        heartRateLine = reads.heartRate
    }

    private func askAgain() async {
        asking = true
        askResult = await logger.askForHealthAccessAgain()
        asking = false
        await check()
    }

    /// "Wed, Dec 2, 3:42 PM": when the phone received the Watch's report.
    private static let received: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("EEEMMMdjmm")
        return formatter
    }()
}

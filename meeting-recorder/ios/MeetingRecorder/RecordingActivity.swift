import ActivityKit
import AppIntents
import Foundation

struct RecordingActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var started: Date
        var pausedAt: Date?

        var pausedDuration: Duration? {
            pausedAt.map { .seconds(max(0, Int($0.timeIntervalSince(started)))) }
        }
    }

    var meetingID: UUID
}

@MainActor
enum RecordingActivityControl {
    static var stop: ((UUID) async -> Void)?
    static var setPaused: ((UUID, Bool) async throws -> Void)?
}

struct SetRecordingPausedIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "녹음 일시정지 또는 재개"

    @Parameter(title: "녹음 ID")
    var meetingID: String

    @Parameter(title: "일시정지")
    var paused: Bool

    init() {}
    init(meetingID: UUID, paused: Bool) {
        self.meetingID = meetingID.uuidString
        self.paused = paused
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        if let id = UUID(uuidString: meetingID) {
            try await RecordingActivityControl.setPaused?(id, paused)
        }
        return .result()
    }
}

struct StopRecordingIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "녹음 종료"

    @Parameter(title: "녹음 ID")
    var meetingID: String

    init() {}
    init(meetingID: UUID) { self.meetingID = meetingID.uuidString }

    @MainActor
    func perform() async throws -> some IntentResult {
        if let id = UUID(uuidString: meetingID) {
            await RecordingActivityControl.stop?(id)
        }
        return .result()
    }
}

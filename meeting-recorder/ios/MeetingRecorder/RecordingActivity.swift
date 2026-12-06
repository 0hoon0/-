import ActivityKit
import AppIntents
import Foundation

struct RecordingActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var started: Date
    }

    var meetingID: UUID
}

@MainActor
enum RecordingActivityControl {
    static var stop: ((UUID) async -> Void)?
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

import ActivityKit
import SwiftUI
import WidgetKit

@main
struct RecordingWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(context.state.pausedAt == nil ? "회의록 · 녹음 중" : "회의록 · 일시정지",
                          systemImage: statusIcon(context.state))
                        .font(.headline)
                    Spacer()
                    elapsed(context.state).foregroundStyle(.secondary)
                }
                controls(context)
            }
            .padding(16)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.state.pausedAt == nil ? "녹음 중" : "일시정지",
                          systemImage: statusIcon(context.state))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    elapsed(context.state)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    controls(context)
                }
            } compactLeading: {
                Image(systemName: statusIcon(context.state)).foregroundStyle(.red)
            } compactTrailing: {
                elapsed(context.state).frame(maxWidth: 44)
            } minimal: {
                Image(systemName: statusIcon(context.state)).foregroundStyle(.red)
            }
        }
    }

    private func statusIcon(_ state: RecordingActivityAttributes.ContentState) -> String {
        state.pausedAt == nil ? "mic.fill" : "pause.fill"
    }

    private func elapsed(_ state: RecordingActivityAttributes.ContentState) -> some View {
        Group {
            if let duration = state.pausedDuration {
                Text(duration.formatted(.time(pattern: .minuteSecond)))
            } else {
                Text(state.started, style: .timer)
            }
        }.monospacedDigit()
    }

    private func controls(_ context: ActivityViewContext<RecordingActivityAttributes>) -> some View {
        let id = context.attributes.meetingID
        let isPaused = context.state.pausedAt != nil
        return HStack {
            Button(intent: SetRecordingPausedIntent(meetingID: id, paused: !isPaused)) {
                Label(isPaused ? "녹음 재개" : "일시정지", systemImage: isPaused ? "play.fill" : "pause.fill")
                    .frame(maxWidth: .infinity)
            }.buttonStyle(.bordered)
            Button(intent: StopRecordingIntent(meetingID: id)) {
                Label("녹음 종료", systemImage: "stop.fill").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).tint(.red)
        }
        .font(.footnote.bold())
    }
}

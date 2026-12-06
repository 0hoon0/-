import ActivityKit
import SwiftUI
import WidgetKit

@main
struct RecordingWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            HStack(spacing: 16) {
                Image(systemName: "mic.circle.fill").font(.title).foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 4) {
                    Text("회의록 · 녹음 중").font(.headline)
                    Text(context.state.started, style: .timer)
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                stopButton(context.attributes.meetingID)
            }
            .padding(16)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("녹음 중", systemImage: "mic.fill").foregroundStyle(.red)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.started, style: .timer).monospacedDigit()
                }
                DynamicIslandExpandedRegion(.bottom) {
                    stopButton(context.attributes.meetingID)
                }
            } compactLeading: {
                Image(systemName: "mic.fill").foregroundStyle(.red)
            } compactTrailing: {
                Text(context.state.started, style: .timer).monospacedDigit().frame(maxWidth: 44)
            } minimal: {
                Image(systemName: "mic.fill").foregroundStyle(.red)
            }
        }
    }

    private func stopButton(_ id: UUID) -> some View {
        Button(intent: StopRecordingIntent(meetingID: id)) {
            Label("녹음 종료", systemImage: "stop.fill")
                .font(.footnote.bold())
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
    }
}

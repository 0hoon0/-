import AVFoundation
import Combine
import GoogleSignIn
import SwiftUI

@main
@MainActor
struct MeetingRecorderApp: App {
    @StateObject private var model = Workspace()
    @Environment(\.scenePhase) private var phase
    @State private var alertMessage = ""
    @State private var showingError = false

    var body: some Scene {
        WindowGroup {
            Home()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(.mint)
                .task {
                    await model.removeStaleRecordingActivities()
                    await model.restoreGoogle()
                    await model.uploadPending()
                }
                .onOpenURL { url in _ = GIDSignIn.sharedInstance.handle(url) }
                .onChange(of: phase) { _, value in
                    if value == .active { Task { await model.uploadPending() } }
                }
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
                    guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                          type == AVAudioSession.InterruptionType.began.rawValue else { return }
                    Task { await model.handleAudioInterruption("다른 앱 또는 통화가 마이크를 사용해 현재 녹음을 저장했습니다.") }
                }
                .onReceive(model.$error.compactMap { $0 }.receive(on: DispatchQueue.main)) { message in
                    alertMessage = message
                    showingError = true
                    Task { if model.error == message { model.error = nil } }
                }
                .alert("회의록", isPresented: $showingError) {
                    Button("확인", role: .cancel) {}
                } message: {
                    Text(alertMessage)
                }
        }
    }
}

private struct Language: Identifiable {
    let id: String
    let name: String

    init(_ id: String, _ name: String) {
        self.id = id
        self.name = name
    }
}

private let languages: [Language] = [
    .init("ko", "한국어"), .init("en", "영어"), .init("ja", "일본어"), .init("zh", "중국어"),
    .init("es", "스페인어"), .init("fr", "프랑스어"), .init("de", "독일어")
]

struct Home: View {
    @EnvironmentObject private var model: Workspace
    @State private var title = ""
    @AppStorage("sourceLanguage") private var source = "auto"
    @AppStorage("targetLanguage") private var target = "ko"
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Text("대화에 집중하세요.\n기록은 회의록에.")
                        .font(.system(size: 34, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    recorder
                    if model.active != nil { captions }
                    else { recent }
                }
                .padding(20)
            }
            .background(Color(red: 0.045, green: 0.065, blue: 0.09))
            .navigationTitle("회의록")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("설정", systemImage: "gearshape") { showSettings = true }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .navigationDestination(for: UUID.self) { id in Detail(id: id) }
        }
    }

    private var recorder: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "waveform").foregroundStyle(.mint)
                Text(model.active == nil ? "새 녹음" : "녹음 중").font(.headline)
                Spacer()
                if let meeting = model.active {
                    Text(meeting.started, style: .timer).monospacedDigit().foregroundStyle(.red)
                }
            }
            if model.active == nil {
                TextField("회의 제목", text: $title).textFieldStyle(.roundedBorder)
                HStack {
                    Picker("원본", selection: $source) {
                        Text("자동 감지").tag("auto")
                        ForEach(languages) { Text($0.name).tag($0.id) }
                    }.accessibilityLabel("원본 언어")
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    Picker("번역", selection: $target) {
                        ForEach(languages) { Text($0.name).tag($0.id) }
                    }.accessibilityLabel("번역 언어")
                }
            } else {
                Text(model.active?.title ?? "").font(.title3.bold())
                Label("화면을 잠가도 녹음이 계속됩니다", systemImage: "lock")
                    .font(.footnote).foregroundStyle(.secondary)
                if let notice = model.lockScreenNotice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Button {
                if model.active != nil { Task { await model.stop(); title = "" } }
                else { Task { await model.start(title: title, source: source, target: target) } }
            } label: {
                Label(model.finishing ? "녹음 저장 중" : (model.active == nil ? "녹음 시작" : "녹음 종료"),
                      systemImage: model.active == nil ? "mic.fill" : "stop.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .tint(model.active == nil ? .mint : .red)
            .foregroundStyle(model.active == nil ? .black : .white)
            .disabled(model.starting || model.finishing)
        }
        .padding(20)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 24))
    }

    private var captions: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("실시간 자막과 번역").font(.title2.bold())
            Text(model.liveStatus).font(.footnote).foregroundStyle(.secondary)
            ForEach(model.lines.reversed()) { line in
                VStack(alignment: .leading, spacing: 5) {
                    Text(line.translation.isEmpty ? line.text : line.translation).font(.body)
                    if line.translation != line.text && !line.translation.isEmpty {
                        Text(line.text).foregroundStyle(.secondary).font(.subheadline)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    private var recent: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("최근 회의").font(.title2.bold())
            if model.meetings.isEmpty {
                Text("첫 녹음을 시작하면 여기에 표시됩니다.").foregroundStyle(.secondary).padding(.vertical, 12)
            }
            ForEach(model.meetings) { meeting in
                NavigationLink(value: meeting.id) {
                    HStack(spacing: 14) {
                        Image(systemName: "waveform").foregroundStyle(.mint)
                            .frame(width: 40, height: 40).background(.mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(meeting.title).font(.headline).foregroundStyle(.primary)
                            Text(meeting.started.formatted(date: .abbreviated, time: .shortened))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.analyzing.contains(meeting.id) { ProgressView() }
                        if meeting.uploaded { Image(systemName: "checkmark.icloud").foregroundStyle(.mint) }
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(12).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
                }.buttonStyle(.plain)
            }
        }
    }
}

struct Detail: View {
    @EnvironmentObject private var model: Workspace
    let id: UUID
    @State private var pending: MeetingEvent?
    @State private var showSettings = false

    var body: some View {
        if let meeting = model.meetings.first(where: { $0.id == id }) {
            List {
                Section("녹음 파일") {
                    Button("재생 / 정지", systemImage: "play.circle") { Task { await model.play(meeting) } }
                    if meeting.uploaded {
                        Label("Google Drive 저장 완료", systemImage: "checkmark.icloud")
                    } else {
                        Button("Google Drive에 저장", systemImage: "icloud.and.arrow.up") {
                            Task { await model.upload(id) }
                        }.disabled(model.uploading.contains(id))
                    }
                    if model.uploading.contains(id) { ProgressView("업로드 중") }
                }
                if let analysis = meeting.analysis {
                    if let warnings = analysis.warnings, !warnings.isEmpty {
                        Section("분석 안내") {
                            ForEach(Array(warnings.enumerated()), id: \.offset) { Text($0.element) }
                            Button("분석 다시 시도") { Task { await model.analyze(id) } }
                                .disabled(model.analyzing.contains(id))
                        }
                    }
                    Section("핵심 요약") {
                        if analysis.summary.isEmpty { Text("요약할 대화가 감지되지 않았습니다.") }
                        ForEach(Array(analysis.summary.enumerated()), id: \.offset) { Text($0.element) }
                    }
                    if !analysis.actions.isEmpty {
                        Section("할 일") {
                            ForEach(Array(analysis.actions.enumerated()), id: \.offset) { Text($0.element) }
                        }
                    }
                    Section("일정 후보") {
                        if analysis.events.isEmpty { Text("등록할 일정이 감지되지 않았습니다.") }
                        ForEach(analysis.events) { event in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(event.title).font(.headline)
                                Text(eventTime(event)).font(.subheadline).foregroundStyle(.secondary)
                                if !event.evidence.isEmpty {
                                    Text(event.evidence).font(.footnote).foregroundStyle(.secondary)
                                }
                                if meeting.addedEvents.contains(event.id) { Label("등록 완료", systemImage: "checkmark") }
                                else {
                                    Button("Google Calendar에 등록") { pending = event }
                                        .buttonStyle(.borderless).disabled(model.adding.contains(id.uuidString + event.id))
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                    if !analysis.translation.isEmpty {
                        Section("전체 번역") { Text(analysis.translation).textSelection(.enabled) }
                    }
                    Section("화자별 기록") {
                        ForEach(analysis.segments) { segment in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("화자 \(segment.speaker) · \(elapsed(segment.start))")
                                    .font(.caption.bold()).foregroundStyle(.mint)
                                Text(segment.text).textSelection(.enabled)
                            }.padding(.vertical, 4)
                        }
                    }
                } else {
                    Section("회의 분석") {
                        if model.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("화자 분리는 녹음이 끝난 뒤 분석 서버에서 실행합니다. 먼저 HTTPS 서버를 연결하세요.")
                                .foregroundStyle(.secondary)
                            Button("분석 서버 연결") { showSettings = true }
                        } else if model.analyzing.contains(id) { ProgressView("화자 분리 및 분석 중") }
                        else {
                            Button("화자 분리 · 요약 · 번역 시작") { Task { await model.analyze(id) } }
                        }
                    }
                }
            }
            .navigationTitle(meeting.title)
            .sheet(isPresented: $showSettings) { SettingsView() }
            .confirmationDialog("이 일정을 등록할까요?", isPresented: Binding(
                get: { pending != nil }, set: { if !$0 { pending = nil } }
            ), presenting: pending) { event in
                Button("등록") { Task { await model.add(event, meeting: id) } }
            } message: { event in
                Text(event.title + "\n" + eventTime(event))
            }
        }
    }

    private func eventTime(_ event: MeetingEvent) -> String {
        let parser = ISO8601DateFormatter()
        guard let start = parser.date(from: event.start), let end = parser.date(from: event.end) else {
            return event.start + " – " + event.end
        }
        let formatter = DateIntervalFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: start, to: end)
    }

    private func elapsed(_ time: Double) -> String {
        let seconds = Int(max(0, time))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

struct SettingsView: View {
    @EnvironmentObject private var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var server = ""
    @State private var automaticDrive = false
    @State private var connecting = false
    @State private var checkingServer = false
    @State private var analysisStatus: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("음성 분석 서버") {
                    TextField("https://…", text: $server)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onChange(of: server) { _, _ in
                            Task { if model.server != server { model.server = server } }
                        }
                    SecureField("연결 토큰", text: $token).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("저장 및 연결 확인") {
                        Task { await checkServer() }
                    }.disabled(checkingServer)
                    if checkingServer { ProgressView("분석 서버 확인 중") }
                    if let analysisStatus { Text(analysisStatus).font(.footnote) }
                    Text("서버 연결 시 오디오가 음성 인식, 번역 및 요약을 위해 전송됩니다.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Google 연결") {
                    if let problem = Google.configurationIssue {
                        Text(problem).font(.footnote).foregroundStyle(.secondary)
                    }
                    connectButton("Google Calendar", scope: Google.calendar, icon: "calendar")
                    connectButton("Google Drive", scope: Google.drive, icon: "externaldrive")
                    Toggle("녹음 후 Drive에 자동 저장", isOn: $automaticDrive)
                        .onChange(of: automaticDrive) { _, _ in
                            Task {
                                guard model.automaticDrive != automaticDrive else { return }
                                model.automaticDrive = automaticDrive
                                if automaticDrive { await model.uploadPending() }
                            }
                        }
                    Text("회의 녹음 폴더 안에서 녹음 월별로 파일을 정리합니다.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if !model.scopes.isEmpty { Button("Google 연결 해제") { model.disconnect() } }
                }
            }
            .navigationTitle("설정")
            .toolbar { Button("완료") { dismiss() } }
            .onAppear {
                token = model.token
                server = model.server
                automaticDrive = model.automaticDrive
            }
        }
    }

    private func checkServer() async {
        checkingServer = true
        analysisStatus = nil
        defer { checkingServer = false }
        model.server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        model.saveToken(token.trimmingCharacters(in: .whitespacesAndNewlines))
        do {
            try await model.checkAnalysisServer()
            analysisStatus = "분석 서버와 화자 분리 모델에 연결했습니다."
        } catch {
            analysisStatus = error.localizedDescription
        }
    }

    private func connectButton(_ name: String, scope: String, icon: String) -> some View {
        Button {
            connecting = true
            Task { await model.connect(scope); connecting = false }
        } label: {
            HStack {
                Label(name, systemImage: icon)
                Spacer()
                Text(model.scopes.contains(scope) ? "연결됨" : "연결")
            }
        }.disabled(connecting || Google.configurationIssue != nil || model.scopes.contains(scope))
    }
}

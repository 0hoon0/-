import ActivityKit
import AVFoundation
import GoogleSignIn
import SwiftUI
import UIKit

@MainActor
final class Workspace: ObservableObject {
    @Published private(set) var meetings: [Meeting] = []
    @Published private(set) var active: Meeting?
    @Published private(set) var lines: [LiveLine] = []
    @Published private(set) var starting = false
    @Published private(set) var finishing = false
    @Published private(set) var lockScreenNotice: String?
    @Published private(set) var analyzing: Set<UUID> = []
    @Published private(set) var uploading: Set<UUID> = []
    @Published private(set) var adding: Set<String> = []
    @Published private(set) var scopes: [String] = []
    @Published var error: String?
    @Published var liveStatus = ""
    @Published var server = UserDefaults.standard.string(forKey: "analysisServer") ?? "" {
        didSet { UserDefaults.standard.set(server, forKey: "analysisServer") }
    }
    @Published private(set) var token = Credential.read()
    @Published var automaticDrive = UserDefaults.standard.bool(forKey: "automaticDrive") {
        didSet { UserDefaults.standard.set(automaticDrive, forKey: "automaticDrive") }
    }

    private let audio = AudioDevice()
    private var recordingActivity: Activity<RecordingActivityAttributes>?
    private var live: Task<Void, Never>?
    private var startingRecording: UUID?
    private var startupInterruption: String?
    private var uploadTail: Task<Void, Never>?
    private var indexReadable = true
    private var api: API { API(base: server, token: token) }

    init() {
        RecordingActivityControl.stop = { [weak self] id in
            guard let self, self.active?.id == id else { return }
            await self.stop()
        }
        do {
            try FileManager.default.createDirectory(at: Meeting.directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            if FileManager.default.fileExists(atPath: Meeting.index.path) {
                meetings = try JSONDecoder().decode([Meeting].self, from: Data(contentsOf: Meeting.index))
            }
        } catch {
            indexReadable = false
            self.error = "저장된 회의 목록을 열 수 없습니다. \(error.localizedDescription)"
        }
    }

    func saveToken(_ value: String) {
        do { try Credential.save(value); token = value }
        catch { self.error = error.localizedDescription }
    }

    func checkAnalysisServer() async throws {
        try await api.check()
    }

    func restoreGoogle() async {
        guard Google.configurationIssue == nil else { return }
        if GIDSignIn.sharedInstance.hasPreviousSignIn() {
            _ = try? await GIDSignIn.sharedInstance.restorePreviousSignIn()
        }
        updateScopes()
    }

    func connect(_ scope: String) async {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
              var presenter = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
            error = "Google 로그인 화면을 열 수 없습니다. 앱을 다시 열고 연결을 시도하세요."
            return
        }
        while let next = presenter.presentedViewController { presenter = next }
        do {
            try await Google.connect(scope, presenter: presenter)
            updateScopes()
            if scope == Google.drive { await uploadPending() }
        } catch { self.error = error.localizedDescription }
    }

    func disconnect() {
        GIDSignIn.sharedInstance.signOut()
        updateScopes()
    }

    private func updateScopes() {
        scopes = GIDSignIn.sharedInstance.currentUser?.grantedScopes ?? []
    }

    func start(title: String, source: String, target: String) async {
        guard active == nil, !starting, indexReadable else { return }
        starting = true
        defer {
            starting = false
            startingRecording = nil
            startupInterruption = nil
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            error = "아이폰 설정에서 회의록의 마이크 권한을 허용하세요."
            return
        }
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let meeting = Meeting(title: cleaned.isEmpty ? "새 회의" : cleaned, source: source, target: target)
        startingRecording = meeting.id
        let stream = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(5))
        let service = api
        let liveEnabled = !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        lines = []
        liveStatus = liveEnabled ? "음성을 기다리는 중" : "로컬 녹음 · 분석 서버를 연결하면 실시간 자막을 볼 수 있습니다."
        var audioStarted = false
        do {
            try await audio.start(at: meeting.file, chunk: { [weak self] audio in
                guard liveEnabled else { return }
                if case .dropped = stream.continuation.yield(audio) {
                    Task { @MainActor [weak self] in
                        guard self?.active?.id == meeting.id else { return }
                        self?.liveStatus = "네트워크 지연으로 일부 실시간 자막이 생략됐습니다."
                    }
                }
            }, failure: { [weak self] error in
                Task { @MainActor [weak self] in
                    await self?.interruptRecording(meeting.id, reason: "녹음 저장 오류: " + error.localizedDescription)
                }
            }, routeChanged: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.interruptRecording(meeting.id, reason: "오디오 입력이 변경되어 현재 녹음을 저장했습니다.")
                }
            })
            audioStarted = true
            let updated = [meeting] + meetings
            try persist(updated)
            meetings = updated
            active = meeting
        } catch {
            if audioStarted { await audio.stop() }
            stream.continuation.finish()
            try? FileManager.default.removeItem(at: meeting.file)
            self.error = error.localizedDescription
            return
        }
        if let startupInterruption {
            stream.continuation.finish()
            await stop(interruption: startupInterruption)
            return
        }
        showRecordingActivity(for: meeting)
        live = Task { [weak self] in
            defer { stream.continuation.finish() }
            for await audio in stream.stream {
                guard !Task.isCancelled, let self, self.active?.id == meeting.id else { return }
                do {
                    let line = try await service.live(audio, meeting: meeting)
                    guard !Task.isCancelled, self.active?.id == meeting.id else { return }
                    if !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.lines.append(line)
                        if self.lines.count > 150 { self.lines.removeFirst() }
                        self.liveStatus = "실시간 자막 · 약 5초 단위"
                    }
                } catch {
                    guard !Task.isCancelled, self.active?.id == meeting.id else { return }
                    self.liveStatus = error.localizedDescription
                }
            }
        }
    }

    func handleAudioInterruption(_ reason: String) async {
        guard let id = active?.id ?? startingRecording else { return }
        await interruptRecording(id, reason: reason)
    }

    private func interruptRecording(_ id: UUID, reason: String) async {
        if active?.id == id {
            await stop(interruption: reason)
        } else if startingRecording == id {
            startupInterruption = reason
        }
    }

    func stop(interruption: String? = nil) async {
        guard let meeting = active, !finishing else { return }
        finishing = true
        live?.cancel()
        live = nil
        await audio.stop()
        if let recordingActivity {
            await recordingActivity.end(nil, dismissalPolicy: .immediate)
            self.recordingActivity = nil
        }
        active = nil
        lockScreenNotice = nil
        finishing = false
        if let interruption { error = interruption }
        Task {
            async let drive: Void = uploadAutomatically(meeting.id)
            if !server.isEmpty && interruption == nil { await analyze(meeting.id) }
            _ = await drive
        }
    }

    func removeStaleRecordingActivities() async {
        let activeID = active?.id
        for activity in Activity<RecordingActivityAttributes>.activities where activity.attributes.meetingID != activeID {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func showRecordingActivity(for meeting: Meeting) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            lockScreenNotice = "아이폰 설정에서 실시간 현황을 켜면 잠금 화면에 녹음 시간을 표시합니다."
            return
        }
        do {
            recordingActivity = try Activity.request(
                attributes: RecordingActivityAttributes(meetingID: meeting.id),
                content: ActivityContent(state: .init(started: meeting.started), staleDate: nil),
                pushType: nil
            )
            lockScreenNotice = nil
        } catch {
            lockScreenNotice = "잠금 화면에 녹음 상태를 표시할 수 없습니다. 녹음은 계속됩니다."
        }
    }

    func analyze(_ id: UUID) async {
        guard let meeting = meetings.first(where: { $0.id == id }), active?.id != id,
              analyzing.insert(id).inserted else { return }
        defer { analyzing.remove(id) }
        do {
            let result = try await api.analyze(meeting)
            try update(id) { $0.analysis = result }
        } catch { self.error = error.localizedDescription }
    }

    func play(_ meeting: Meeting) async {
        guard active == nil, !starting else { return }
        do { try await audio.play(meeting.file) }
        catch { self.error = error.localizedDescription }
    }

    private func uploadAutomatically(_ id: UUID) async {
        guard automaticDrive, scopes.contains(Google.drive) else { return }
        await upload(id)
    }

    func uploadPending() async {
        guard automaticDrive, scopes.contains(Google.drive) else { return }
        let pending = meetings.filter { !$0.uploaded && $0.id != active?.id }.map(\.id)
        for id in pending { await upload(id) }
    }

    func upload(_ id: UUID) async {
        guard let meeting = meetings.first(where: { $0.id == id }), !meeting.uploaded, active?.id != id,
              uploading.insert(id).inserted else { return }
        let previous = uploadTail
        let pending = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.uploading.remove(id) }
            do {
                try await Google.upload(meeting)
                try self.update(id) { $0.uploaded = true }
            } catch { self.error = error.localizedDescription }
        }
        uploadTail = pending
        await pending.value
    }

    func add(_ event: MeetingEvent, meeting id: UUID) async {
        let key = id.uuidString + event.id
        guard let meeting = meetings.first(where: { $0.id == id }),
              !meeting.addedEvents.contains(event.id), adding.insert(key).inserted else { return }
        defer { adding.remove(key) }
        do {
            try await Google.create(event, meeting: meeting)
            try update(id) { $0.addedEvents.append(event.id) }
        } catch { self.error = error.localizedDescription }
    }

    private func update(_ id: UUID, change: (inout Meeting) -> Void) throws {
        guard let index = meetings.firstIndex(where: { $0.id == id }) else { return }
        var updated = meetings
        change(&updated[index])
        try persist(updated)
        meetings = updated
    }

    private func persist(_ updated: [Meeting]? = nil) throws {
        guard indexReadable else { throw AppError("회의 목록을 저장할 수 없습니다.") }
        try JSONEncoder().encode(updated ?? meetings).write(to: Meeting.index,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

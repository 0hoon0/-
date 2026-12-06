import ActivityKit
import AVFoundation
import GoogleSignIn
import SwiftUI
import UIKit
import UserNotifications

@MainActor
final class Workspace: ObservableObject {
    static let shared = Workspace()
    @Published private(set) var meetings: [Meeting] = []
    @Published private(set) var active: Meeting?
    @Published private(set) var lines: [LiveLine] = []
    @Published private(set) var liveDrafts: [LiveLine] = []
    @Published private(set) var starting = false
    @Published private(set) var finishing = false
    @Published private(set) var changingPause = false
    @Published private(set) var recordingClock: RecordingActivityAttributes.ContentState?
    @Published private(set) var lockScreenNotice: String?
    @Published private(set) var analyzing: Set<UUID> = []
    @Published private(set) var uploading: Set<UUID> = []
    @Published private(set) var adding: Set<String> = []
    @Published private(set) var scopes: [String] = []
    @Published var calendarSuggestion: (meeting: UUID, event: MeetingEvent)?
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
    private var notifying: Set<UUID> = []
    private var indexReadable = true
    private var api: API { API(base: server, token: token) }

    init() {
        RecordingActivityControl.stop = { [weak self] id in
            guard let self, self.active?.id == id else { return }
            await self.stop()
        }
        RecordingActivityControl.setPaused = { [weak self] id, paused in
            guard let self else { return }
            try await self.setPaused(paused, for: id)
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
        let meeting = Meeting(title: cleaned.isEmpty ? "새 회의" : cleaned, automaticTitle: cleaned.isEmpty,
                              source: source, target: target)
        startingRecording = meeting.id
        let stream = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(2))
        let service = api
        let liveEnabled = !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        lines = []
        liveDrafts = []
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
            recordingClock = .init(started: meeting.started)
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
        Task { await CalendarNotifications.requestPermission() }
        live = Task { [weak self] in
            defer { stream.continuation.finish() }
            await withTaskGroup(of: Void.self) { group in
                var window = 0
                for await audio in stream.stream {
                    guard !Task.isCancelled else { return }
                    if window >= 2 { await group.next() }
                    let currentWindow = window
                    window += 1
                    group.addTask { [weak self] in
                        await self?.showLiveCaptions(audio, service: service, meeting: meeting, window: currentWindow)
                    }
                }
            }
        }
    }

    private func showLiveCaptions(_ audio: Data, service: API, meeting: Meeting, window: Int) async {
        defer {
            if active?.id == meeting.id { liveDrafts.removeAll { $0.window == window } }
        }
        do {
            try await service.live(audio, meeting: meeting) { event in
                guard !Task.isCancelled, active?.id == meeting.id else { return }
                if event.type == .warning {
                    if recordingClock?.pausedAt == nil { liveStatus = event.text }
                    return
                }
                guard let eventID = event.id else { return }
                let id = "\(window)-\(eventID)"
                switch event.type {
                case .delta:
                    if let index = liveDrafts.firstIndex(where: { $0.id == id }) {
                        liveDrafts[index].text += event.text
                    } else {
                        liveDrafts.append(.init(id: id, window: window, text: event.text))
                    }
                case .segment:
                    liveDrafts.removeAll { $0.id == id }
                    lines.append(.init(id: id, window: window, speaker: event.speaker, text: event.text))
                    lines.sort { $0.window < $1.window }
                    if lines.count > 150 { lines.removeFirst(lines.count - 150) }
                case .translation:
                    if let index = lines.firstIndex(where: { $0.id == id }) {
                        lines[index].translation = event.text
                    }
                case .warning:
                    break
                }
                if recordingClock?.pausedAt == nil { liveStatus = "실시간 화자별 자막" }
            }
        } catch {
            if !Task.isCancelled, active?.id == meeting.id, recordingClock?.pausedAt == nil {
                liveStatus = error.localizedDescription
            }
        }
    }

    func setPaused(_ paused: Bool, for id: UUID) async throws {
        guard active?.id == id, var clock = recordingClock, !changingPause, !finishing,
              paused == (clock.pausedAt == nil) else { return }
        changingPause = true
        defer { changingPause = false }
        try await audio.setPaused(paused)
        guard active?.id == id, !finishing else { return }
        let now = Date()
        if let pausedAt = clock.pausedAt {
            clock.started = clock.started.addingTimeInterval(max(0, now.timeIntervalSince(pausedAt)))
            clock.pausedAt = nil
            liveStatus = "음성을 기다리는 중"
        } else {
            clock.pausedAt = now
            liveStatus = "일시정지 중"
        }
        recordingClock = clock
        await recordingActivity?.update(ActivityContent(state: clock, staleDate: nil))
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
        recordingClock = nil
        lockScreenNotice = nil
        finishing = false
        if let interruption { error = interruption }
        if interruption == nil && !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do { try update(meeting.id) { $0.pendingAutomaticAnalysis = true } }
            catch { self.error = error.localizedDescription }
        }
        finishInBackground(meeting.id)
    }

    private func finishInBackground(_ id: UUID) {
        var work: Task<Void, Never>?
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "Finish meeting recording") {
            work?.cancel()
            if background != .invalid {
                UIApplication.shared.endBackgroundTask(background)
                background = .invalid
            }
        }
        work = Task {
            defer {
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            }
            if meetings.first(where: { $0.id == id })?.pendingAutomaticAnalysis == true {
                await analyze(id)
            } else {
                await uploadAutomatically(id)
            }
        }
    }

    func finishPendingRecordings() async {
        for id in meetings.filter({ $0.pendingAutomaticAnalysis == true }).map(\.id) {
            await analyze(id)
        }
        let unannounced = meetings.filter { meeting in
            guard let notified = meeting.notifiedEvents, let events = meeting.analysis?.events else { return false }
            return events.contains {
                !notified.contains($0.id) && !meeting.addedEvents.contains($0.id) &&
                    meeting.declinedEvents?.contains($0.id) != true
            }
        }
        for meeting in unannounced where !analyzing.contains(meeting.id) {
            await notifyAboutEvents(for: meeting.id)
        }
        await uploadPending()
    }

    func removeStaleRecordingActivities() async {
        let activeID = active?.id
        for activity in Activity<RecordingActivityAttributes>.activities where activity.attributes.meetingID != activeID {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func showRecordingActivity(for meeting: Meeting) {
        guard let recordingClock, ActivityAuthorizationInfo().areActivitiesEnabled else {
            lockScreenNotice = "아이폰 설정에서 실시간 현황을 켜면 잠금 화면에 녹음 시간을 표시합니다."
            return
        }
        do {
            recordingActivity = try Activity.request(
                attributes: RecordingActivityAttributes(meetingID: meeting.id),
                content: ActivityContent(state: recordingClock, staleDate: nil),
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
        do {
            let result = try await api.analyze(meeting)
            try Task.checkCancellation()
            try update(id) {
                $0.analysis = result
                $0.pendingAutomaticAnalysis = nil
                if $0.notifiedEvents == nil { $0.notifiedEvents = [] }
                if ($0.automaticTitle ?? ($0.title == "새 회의")), $0.title != result.title,
                   let title = result.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    $0.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    if $0.uploaded || uploading.contains(id) { $0.driveNameNeedsUpdate = true }
                }
            }
            await notifyAboutEvents(for: id)
        } catch {
            if !Task.isCancelled {
                try? update(id) { $0.pendingAutomaticAnalysis = nil }
                self.error = error.localizedDescription
            }
        }
        analyzing.remove(id)
        if !Task.isCancelled {
            if meetings.first(where: { $0.id == id })?.driveNameNeedsUpdate == true, scopes.contains(Google.drive) {
                await upload(id)
            } else {
                await uploadAutomatically(id)
            }
        }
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
        let pending = meetings.filter { (!$0.uploaded || $0.driveNameNeedsUpdate == true) && $0.id != active?.id }.map(\.id)
        for id in pending { await upload(id) }
    }

    func upload(_ id: UUID) async {
        guard let meeting = meetings.first(where: { $0.id == id }), !meeting.uploaded || meeting.driveNameNeedsUpdate == true,
              active?.id != id, !analyzing.contains(id), meeting.pendingAutomaticAnalysis != true,
              uploading.insert(id).inserted else { return }
        let previous = uploadTail
        let pending = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.uploading.remove(id) }
            do {
                while let current = self.meetings.first(where: { $0.id == id }),
                      !current.uploaded || current.driveNameNeedsUpdate == true {
                    try await Google.upload(current)
                    try self.update(id) {
                        $0.uploaded = true
                        $0.driveNameNeedsUpdate = $0.recordingFilename == current.recordingFilename ? nil : true
                    }
                }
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
            CalendarNotifications.remove(meeting: id, event: event.id)
        } catch { self.error = error.localizedDescription }
    }

    func registerFromNotification(meeting id: UUID, event eventID: String) async {
        guard let meeting = meetings.first(where: { $0.id == id }),
              meeting.declinedEvents?.contains(eventID) != true,
              let event = meeting.analysis?.events.first(where: { $0.id == eventID }) else { return }
        if !scopes.contains(Google.calendar) { await restoreGoogle() }
        await add(event, meeting: id)
    }

    func showNotificationSuggestion(meeting id: UUID, event eventID: String) {
        guard let meeting = meetings.first(where: { $0.id == id }), !meeting.addedEvents.contains(eventID),
              meeting.declinedEvents?.contains(eventID) != true,
              let event = meeting.analysis?.events.first(where: { $0.id == eventID }) else { return }
        calendarSuggestion = (id, event)
    }

    func declineNotificationSuggestion(meeting id: UUID, event eventID: String) {
        do {
            try update(id) {
                var declined = $0.declinedEvents ?? []
                declined.insert(eventID)
                $0.declinedEvents = declined
            }
            CalendarNotifications.remove(meeting: id, event: eventID)
        } catch { self.error = error.localizedDescription }
    }

    private func notifyAboutEvents(for id: UUID) async {
        guard let meeting = meetings.first(where: { $0.id == id }), let events = meeting.analysis?.events,
              notifying.insert(id).inserted
        else { return }
        defer { notifying.remove(id) }
        var notified = meeting.notifiedEvents ?? []
        for event in events where !meeting.addedEvents.contains(event.id) && !notified.contains(event.id) &&
            meeting.declinedEvents?.contains(event.id) != true {
            if await CalendarNotifications.send(event, meeting: id) {
                notified.insert(event.id)
                let current = meetings.first(where: { $0.id == id })
                if current?.addedEvents.contains(event.id) == true || current?.declinedEvents?.contains(event.id) == true {
                    CalendarNotifications.remove(meeting: id, event: event.id)
                }
            }
        }
        if notified != (meeting.notifiedEvents ?? []) { try? update(id) { $0.notifiedEvents = notified } }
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

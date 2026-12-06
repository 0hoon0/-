import Foundation
import GoogleSignIn
import Security
import UIKit

enum Credential {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "MeetingRecorder",
        kSecAttrAccount as String: "serverToken"
    ]
    static func read() -> String {
        var search = query
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    static func save(_ value: String) throws {
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound { return }
        } else {
            let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
            var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                var newItem = query.merging(attributes) { _, new in new }
                newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(newItem as CFDictionary, nil)
            }
            if status == errSecSuccess { return }
        }
        throw AppError("서버 토큰을 키체인에 저장할 수 없습니다.")
    }
}

struct API {
    let base: String
    let token: String

    func live(_ audio: Data, meeting: Meeting) async throws -> LiveLine {
        let request = try request("live", meeting: meeting, mime: "audio/wav")
        return try decode(await URLSession.shared.upload(for: request, from: audio))
    }

    func analyze(_ meeting: Meeting) async throws -> Analysis {
        let request = try request("analyze", meeting: meeting, mime: "audio/mp4")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 1_800
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        return try decode(await session.upload(for: request, fromFile: meeting.file))
    }

    private func request(_ route: String, meeting: Meeting, mime: String) throws -> URLRequest {
        guard var url = URL(string: base.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else {
            throw AppError("설정에서 HTTPS 분석 서버 주소를 입력하세요.")
        }
        url.append(path: route)
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.queryItems = [
            .init(name: "source", value: meeting.source), .init(name: "target", value: meeting.target),
            .init(name: "at", value: ISO8601DateFormatter().string(from: meeting.started)),
            .init(name: "tz", value: meeting.timeZone)
        ]
        guard let endpoint = parts.url else { throw AppError("분석 서버 주소가 올바르지 않습니다.") }
        var request = URLRequest(url: endpoint, timeoutInterval: route == "live" ? 45 : 1_800)
        request.httpMethod = "POST"
        request.setValue(mime, forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        return request
    }

    private func decode<T: Decodable>(_ result: (Data, URLResponse)) throws -> T {
        let (data, response) = result
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            let body = try? JSONDecoder().decode([String: String].self, from: data)
            throw AppError(body?["error"] ?? "분석 서버에 연결할 수 없습니다.")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

@MainActor
enum Google {
    static let drive = "https://www.googleapis.com/auth/drive.file"
    static let calendar = "https://www.googleapis.com/auth/calendar.events"

    static func connect(_ scope: String, presenter: UIViewController) async throws {
        guard let client = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String,
              client.hasSuffix(".apps.googleusercontent.com") else {
            throw AppError("Xcode 빌드 설정에 Google iOS OAuth 클라이언트를 등록하세요.")
        }
        if let user = GIDSignIn.sharedInstance.currentUser {
            if user.grantedScopes?.contains(scope) != true {
                _ = try await user.addScopes([scope], presenting: presenter)
            }
        } else {
            _ = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenter, hint: nil, additionalScopes: [scope])
        }
    }

    static func create(_ event: MeetingEvent, meeting: Meeting) async throws {
        let hour = ISO8601DateFormatter()
        guard let start = hour.date(from: event.start), let end = hour.date(from: event.end), start < end else {
            throw AppError("일정의 시작 및 종료 시간을 확인하세요.")
        }
        let identity = Data(event.id.utf8)
        let key = SHA256Identifier.make(meeting.id.uuidString, identity)
        _ = try await request("https://www.googleapis.com/calendar/v3/calendars/primary/events", scope: calendar, json: [
            "id": key, "summary": event.title, "description": event.evidence,
            "start": ["dateTime": event.start], "end": ["dateTime": event.end]
        ], acceptConflict: true)
    }

    static func upload(_ meeting: Meeting) async throws {
        let root = try await folder("회의 녹음", key: "meeting-recorder-root", parent: nil)
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: meeting.timeZone)
        formatter.dateFormat = "yyyy-MM"
        let month = formatter.string(from: meeting.started)
        let parent = try await folder(month, key: "meeting-recorder-" + month, parent: root)
        let identifier = meeting.id.uuidString.lowercased()
        if try await find(identifier, parent: parent) != nil { return }
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let name = formatter.string(from: meeting.started) + " " + meeting.title + ".m4a"
        let (_, response) = try await request(
            "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable",
            scope: drive, json: ["name": name, "parents": [parent], "appProperties": ["meetingRecorderId": identifier]],
            fields: ["X-Upload-Content-Type": "audio/mp4"]
        )
        guard let location = response.value(forHTTPHeaderField: "Location"), let url = URL(string: location),
              url.scheme == "https", let host = url.host,
              (host == "googleapis.com" || host.hasSuffix(".googleapis.com")) else {
            throw AppError("Google Drive 업로드 주소를 받지 못했습니다.")
        }
        var upload = URLRequest(url: url, timeoutInterval: 600)
        upload.httpMethod = "PUT"
        upload.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
        let result = try await URLSession.shared.upload(for: upload, fromFile: meeting.file)
        _ = try validate(result)
    }

    private struct DriveFile: Decodable { var id: String }
    private struct DriveList: Decodable { var files: [DriveFile]; var nextPageToken: String? }

    private static func folder(_ name: String, key: String, parent: String?) async throws -> String {
        if let existing = try await find(key, parent: parent) { return existing }
        var data: [String: Any] = [
            "name": name, "mimeType": "application/vnd.google-apps.folder",
            "appProperties": ["meetingRecorderId": key]
        ]
        if let parent { data["parents"] = [parent] }
        let (body, _) = try await request("https://www.googleapis.com/drive/v3/files", scope: drive, json: data)
        return try JSONDecoder().decode(DriveFile.self, from: body).id
    }

    private static func find(_ key: String, parent: String?) async throws -> String? {
        var query = "trashed = false and appProperties has { key='meetingRecorderId' and value='\(key)' }"
        if let parent { query += " and '\(parent)' in parents" }
        var url = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        var page: String?
        repeat {
            url.queryItems = [.init(name: "q", value: query), .init(name: "fields", value: "nextPageToken,files(id)")]
            if let page { url.queryItems?.append(.init(name: "pageToken", value: page)) }
            let (body, _) = try await request(url.url!.absoluteString, scope: drive)
            let result = try JSONDecoder().decode(DriveList.self, from: body)
            if let id = result.files.first?.id { return id }
            page = result.nextPageToken
        } while page != nil
        return nil
    }

    private static func request(_ endpoint: String, scope: String, json: [String: Any]? = nil,
                                fields: [String: String] = [:], acceptConflict: Bool = false) async throws -> (Data, HTTPURLResponse) {
        guard let user = GIDSignIn.sharedInstance.currentUser, user.grantedScopes?.contains(scope) == true else {
            throw AppError("설정에서 해당 Google 서비스를 연결하세요.")
        }
        let refreshed = try await user.refreshTokensIfNeeded()
        var request = URLRequest(url: URL(string: endpoint)!)
        request.setValue("Bearer " + refreshed.accessToken.tokenString, forHTTPHeaderField: "Authorization")
        for (name, value) in fields { request.setValue(value, forHTTPHeaderField: name) }
        if let json {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        let result = try await URLSession.shared.data(for: request)
        return try validate(result, acceptConflict: acceptConflict)
    }

    private static func validate(_ result: (Data, URLResponse), acceptConflict: Bool = false) throws -> (Data, HTTPURLResponse) {
        guard let response = result.1 as? HTTPURLResponse else { throw AppError("Google에서 응답을 받지 못했습니다.") }
        guard (200..<300).contains(response.statusCode) || (acceptConflict && response.statusCode == 409) else {
            throw AppError("Google 요청에 실패했습니다 (\(response.statusCode)). 연결 권한을 확인하세요.")
        }
        return (result.0, response)
    }
}

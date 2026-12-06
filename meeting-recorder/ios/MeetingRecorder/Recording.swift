import AVFoundation
import Foundation

struct Segment: Codable, Identifiable {
    var speaker: String
    var start: Double
    var end: Double
    var text: String
    var id: String { "\(start)-\(end)-\(speaker)-\(text)" }
}

struct MeetingEvent: Codable, Identifiable {
    var title: String
    var start: String
    var end: String
    var evidence: String
    var id: String { "\(start)-\(end)-\(title)" }
}

struct Analysis: Codable {
    var segments: [Segment]
    var summary: [String]
    var actions: [String]
    var events: [MeetingEvent]
    var translation: String
    var warnings: [String]?
}

struct Meeting: Codable, Identifiable {
    var id = UUID()
    var title: String
    var started = Date()
    var timeZone = TimeZone.current.identifier
    var source: String
    var target: String
    var analysis: Analysis?
    var uploaded = false
    var addedEvents: [String] = []
    var file: URL { Self.directory.appending(path: id.uuidString + ".m4a") }
    static let directory = URL.documentsDirectory.appending(path: "Meetings", directoryHint: .isDirectory)
    static let index = directory.appending(path: "index.json")
}

struct LiveLine: Decodable, Identifiable {
    var text: String
    var translation: String
    var id = UUID()
    enum CodingKeys: String, CodingKey { case text, translation }
}

struct AppError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// AVAudioSession calls can block while iOS configures the hardware.
// The serial queue owns every access to capture and player.
final class AudioDevice: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.meetingrecorder.audio-device", qos: .userInitiated)
    private var capture: AudioCapture?
    private var player: AVAudioPlayer?

    func start(at url: URL, chunk: @escaping @Sendable (Data) -> Void,
               failure: @escaping @Sendable (Error) -> Void, routeChanged: @escaping @Sendable () -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    self.player?.stop()
                    self.player = nil
                    let capture = AudioCapture()
                    try capture.start(at: url, chunk: chunk, failure: failure, routeChanged: routeChanged)
                    self.capture = capture
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.capture?.stop()
                self.capture = nil
                continuation.resume()
            }
        }
    }

    func play(_ url: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.togglePlayback(url)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func togglePlayback(_ url: URL) throws {
        guard capture == nil else { return }
        if let player, player.isPlaying, player.url == url {
            player.stop()
            return
        }
        player?.stop()
        try AVAudioSession.sharedInstance().setCategory(.playback)
        let player = try AVAudioPlayer(contentsOf: url)
        guard player.play() else { throw AppError("녹음을 재생할 수 없습니다.") }
        self.player = player
    }
}

private final class AudioCapture {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var samples = Data()
    private var samplePhase = 0.0
    private var configurationObserver: NSObjectProtocol?

    func start(at url: URL, chunk: @escaping @Sendable (Data) -> Void,
               failure: @escaping @Sendable (Error) -> Void, routeChanged: @escaping @Sendable () -> Void) throws {
        let session = AVAudioSession.sharedInstance()
        // The legacy allowBluetooth and current allowBluetoothHFP names use the same SDK flag.
        let bluetoothHeadsetInput = AVAudioSession.CategoryOptions(rawValue: 1 << 2)
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, bluetoothHeadsetInput])
        try session.setActive(true)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            try? session.setActive(false)
            throw AppError("사용할 수 있는 마이크가 없습니다.")
        }
        var tapped = false
        do {
            file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitRateKey: 64_000
            ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: url.path)
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
                self?.consume(buffer, chunk: chunk, failure: failure)
            }
            tapped = true
            engine.prepare()
            try engine.start()
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { _ in routeChanged() }
        } catch {
            if tapped { input.removeTap(onBus: 0) }
            file = nil
            try? session.setActive(false)
            throw error
        }
    }

    private func consume(_ buffer: AVAudioPCMBuffer, chunk: (Data) -> Void, failure: (Error) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard let file else { return }
        do { try file.write(from: buffer) }
        catch {
            self.file = nil
            failure(error)
            return
        }
        guard let channel = buffer.floatChannelData?[0] else { return }
        let stride = buffer.format.sampleRate / 16_000
        let frameCount = Int(buffer.frameLength)
        let channelStride = buffer.stride
        while samplePhase < Double(frameCount) {
            let value = channel[Int(samplePhase) * channelStride]
            var sample = Int16(max(-1, min(1, value)) * 32767).littleEndian
            withUnsafeBytes(of: &sample) { samples.append(contentsOf: $0) }
            samplePhase += stride
        }
        samplePhase -= Double(frameCount)
        if samples.count >= 16_000 * 2 * 5 {
            chunk(Self.wav(samples))
            samples.removeAll(keepingCapacity: true)
        }
    }

    func stop() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        lock.lock()
        file = nil
        samples.removeAll()
        lock.unlock()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private static func wav(_ pcm: Data) -> Data {
        var header = Data()
        func label(_ value: String) { header.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { header.append(contentsOf: $0) }
        }
        label("RIFF"); number(UInt32(pcm.count + 36)); label("WAVEfmt ")
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(UInt32(16_000)); number(UInt32(32_000))
        number(UInt16(2)); number(UInt16(16)); label("data"); number(UInt32(pcm.count))
        header.append(pcm)
        return header
    }
}

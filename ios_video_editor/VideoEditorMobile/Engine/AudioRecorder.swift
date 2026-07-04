import AVFoundation
import AudioToolbox

/// Records the microphone to an m4a (AAC) file while the video preview
/// plays back, so the user can lay down a voiceover directly over the video.
///
/// Uses `.playAndRecord` with `.voiceChat` mode so iOS applies its built-in
/// echo cancellation (reduces the video's own audio bleeding into the mic
/// recording). For best results the user should still use headphones/earbuds.
final class AudioRecorder: NSObject, ObservableObject {
    private var recorder: AVAudioRecorder?
    private(set) var outputURL: URL?
    @Published private(set) var isRecording = false

    var elapsedSeconds: TimeInterval {
        recorder?.currentTime ?? 0
    }

    func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            if #available(iOS 17.0, *) {
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            } else {
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    func start() throws -> URL {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
        try session.setActive(true)

        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("voiceover_\(Int(Date().timeIntervalSince1970)).m4a")

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]

        let newRecorder = try AVAudioRecorder(url: url, settings: settings)
        newRecorder.delegate = self
        newRecorder.prepareToRecord()
        guard newRecorder.record() else {
            throw MediaEngineError.exportFailed("kayıt başlatılamadı")
        }

        recorder = newRecorder
        outputURL = url
        isRecording = true
        return url
    }

    @discardableResult
    func stop() -> URL? {
        recorder?.stop()
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return outputURL
    }
}

extension AudioRecorder: AVAudioRecorderDelegate {
    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        isRecording = false
    }
}

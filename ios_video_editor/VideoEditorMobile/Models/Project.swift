import Foundation

enum ProjectError: LocalizedError {
    case clipNotFound(String)
    case invalidRange
    case splitOutOfRange
    case mismatchedClipSet
    case emptyTimeline

    var errorDescription: String? {
        switch self {
        case .clipNotFound(let id): return "Klip bulunamadı: \(id)"
        case .invalidRange: return "Başlangıç noktası bitiş noktasından önce olmalı"
        case .splitOutOfRange: return "Bölme noktası klibin dışında"
        case .mismatchedClipSet: return "Verilen sıralama mevcut kliplerle eşleşmiyor"
        case .emptyTimeline: return "Timeline'da video klibi yok"
        }
    }
}

struct VideoClip: Identifiable, Codable, Equatable {
    let id: String
    var sourcePath: String
    var inPoint: Double
    var outPoint: Double

    init(id: String = UUID().uuidString, sourcePath: String, inPoint: Double, outPoint: Double) {
        self.id = id
        self.sourcePath = sourcePath
        self.inPoint = inPoint
        self.outPoint = outPoint
    }

    var duration: Double { max(0, outPoint - inPoint) }
}

struct AudioClip: Identifiable, Codable, Equatable {
    let id: String
    var sourcePath: String
    var timelineStart: Double
    var inPoint: Double
    var outPoint: Double?
    var volume: Double
    var name: String

    init(
        id: String = UUID().uuidString,
        sourcePath: String,
        timelineStart: Double,
        inPoint: Double = 0,
        outPoint: Double? = nil,
        volume: Double = 1.0,
        name: String = ""
    ) {
        self.id = id
        self.sourcePath = sourcePath
        self.timelineStart = timelineStart
        self.inPoint = inPoint
        self.outPoint = outPoint
        self.volume = volume
        self.name = name
    }

    var duration: Double? {
        guard let out = outPoint else { return nil }
        return max(0, out - inPoint)
    }
}

/// The timeline: a single video source cut into an ordered sequence of
/// `VideoClip`s, with any number of `AudioClip`s (voiceover / music) layered
/// on top. Mirrors the desktop app's `editor/project.py` model 1:1 so the
/// same mental model (and project JSON shape) works on both platforms.
final class EditorProject: ObservableObject, Codable {
    @Published var sourcePath: String?
    @Published var videoClips: [VideoClip] = []
    @Published var audioClips: [AudioClip] = []
    @Published var keepOriginalAudio: Bool = true

    init(sourcePath: String? = nil) {
        self.sourcePath = sourcePath
    }

    // MARK: - Codable (manual, because @Published isn't auto-synthesized)

    private enum CodingKeys: String, CodingKey {
        case sourcePath, videoClips, audioClips, keepOriginalAudio
    }

    convenience init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(sourcePath: try container.decodeIfPresent(String.self, forKey: .sourcePath))
        self.videoClips = try container.decode([VideoClip].self, forKey: .videoClips)
        self.audioClips = try container.decode([AudioClip].self, forKey: .audioClips)
        self.keepOriginalAudio = try container.decodeIfPresent(Bool.self, forKey: .keepOriginalAudio) ?? true
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(sourcePath, forKey: .sourcePath)
        try container.encode(videoClips, forKey: .videoClips)
        try container.encode(audioClips, forKey: .audioClips)
        try container.encode(keepOriginalAudio, forKey: .keepOriginalAudio)
    }

    // MARK: - Loading a source

    /// Resets the timeline to a single clip spanning the whole source.
    func loadSource(path: String, duration: Double) {
        sourcePath = path
        videoClips = [VideoClip(sourcePath: path, inPoint: 0, outPoint: duration)]
    }

    // MARK: - Video clip editing

    func timelineDuration() -> Double {
        videoClips.reduce(0) { $0 + $1.duration }
    }

    func clipTimelineOffset(id: String) throws -> Double {
        var offset = 0.0
        for clip in videoClips {
            if clip.id == id { return offset }
            offset += clip.duration
        }
        throw ProjectError.clipNotFound(id)
    }

    func splitClip(id: String, atTimelineTime timelineTime: Double) throws {
        var offset = 0.0
        for (index, clip) in videoClips.enumerated() {
            if clip.id == id {
                let localTime = timelineTime - offset
                guard localTime > 0, localTime < clip.duration else {
                    throw ProjectError.splitOutOfRange
                }
                let splitAtSource = clip.inPoint + localTime
                let first = VideoClip(sourcePath: clip.sourcePath, inPoint: clip.inPoint, outPoint: splitAtSource)
                let second = VideoClip(sourcePath: clip.sourcePath, inPoint: splitAtSource, outPoint: clip.outPoint)
                videoClips.replaceSubrange(index...index, with: [first, second])
                return
            }
            offset += clip.duration
        }
        throw ProjectError.clipNotFound(id)
    }

    func trimClip(id: String, newIn: Double? = nil, newOut: Double? = nil) throws {
        guard let index = videoClips.firstIndex(where: { $0.id == id }) else {
            throw ProjectError.clipNotFound(id)
        }
        var clip = videoClips[index]
        if let newIn { clip.inPoint = max(0, newIn) }
        if let newOut { clip.outPoint = newOut }
        guard clip.inPoint < clip.outPoint else { throw ProjectError.invalidRange }
        videoClips[index] = clip
    }

    func deleteClip(id: String) throws {
        guard let index = videoClips.firstIndex(where: { $0.id == id }) else {
            throw ProjectError.clipNotFound(id)
        }
        videoClips.remove(at: index)
    }

    func reorderClips(orderedIds: [String]) throws {
        let currentIds = Set(videoClips.map(\.id))
        guard currentIds == Set(orderedIds), orderedIds.count == videoClips.count else {
            throw ProjectError.mismatchedClipSet
        }
        let byId = Dictionary(uniqueKeysWithValues: videoClips.map { ($0.id, $0) })
        videoClips = orderedIds.map { byId[$0]! }
    }

    // MARK: - Audio clips

    @discardableResult
    func addAudioClip(path: String, timelineStart: Double, duration: Double, volume: Double = 1.0, name: String = "") -> AudioClip {
        let clip = AudioClip(
            sourcePath: path,
            timelineStart: timelineStart,
            inPoint: 0,
            outPoint: duration,
            volume: volume,
            name: name.isEmpty ? (path as NSString).lastPathComponent : name
        )
        audioClips.append(clip)
        return clip
    }

    func removeAudioClip(id: String) throws {
        guard let index = audioClips.firstIndex(where: { $0.id == id }) else {
            throw ProjectError.clipNotFound(id)
        }
        audioClips.remove(at: index)
    }

    func moveAudioClip(id: String, newTimelineStart: Double) throws {
        guard let index = audioClips.firstIndex(where: { $0.id == id }) else {
            throw ProjectError.clipNotFound(id)
        }
        audioClips[index].timelineStart = max(0, newTimelineStart)
    }

    func setAudioVolume(id: String, volume: Double) throws {
        guard let index = audioClips.firstIndex(where: { $0.id == id }) else {
            throw ProjectError.clipNotFound(id)
        }
        audioClips[index].volume = max(0, volume)
    }

    // MARK: - Persistence

    func save(to url: URL) throws {
        let data = try JSONEncoder().encode(self)
        try data.write(to: url, options: .atomic)
    }

    static func load(from url: URL) throws -> EditorProject {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(EditorProject.self, from: data)
    }
}

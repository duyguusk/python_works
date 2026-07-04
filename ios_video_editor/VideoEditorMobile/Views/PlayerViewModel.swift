import AVFoundation

/// Drives the preview `AVPlayer` over the edited timeline. Since every
/// `VideoClip` in a project references the same source file (trims/splits
/// only change in/out points), the preview never has to swap the player's
/// source -- it just seeks within it and, when playback crosses a clip's
/// out-point, jumps to the next clip's in-point to stitch the cuts together.
@MainActor
final class PlayerViewModel: ObservableObject {
    let player = AVPlayer()
    @Published var isPlaying = false
    @Published var playheadTime: Double = 0

    private weak var project: EditorProject?
    private var activeClipIndex = 0
    private var timeObserver: Any?

    func attach(project: EditorProject) {
        self.project = project
    }

    func loadSource(url: URL) {
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        activeClipIndex = 0
        playheadTime = 0
        installTimeObserverIfNeeded()
    }

    private func installTimeObserverIfNeeded() {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.05, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in self?.handleTimeUpdate(time.seconds) }
        }
    }

    private func handleTimeUpdate(_ sourcePos: Double) {
        guard let project, activeClipIndex < project.videoClips.count else { return }
        let clip = project.videoClips[activeClipIndex]

        if sourcePos >= clip.outPoint - 0.03 {
            if activeClipIndex + 1 < project.videoClips.count {
                activeClipIndex += 1
                let next = project.videoClips[activeClipIndex]
                player.seek(to: CMTime(seconds: next.inPoint, preferredTimescale: 600))
            } else if isPlaying {
                player.pause()
                isPlaying = false
            }
        }
        playheadTime = timelineTime(forSourcePos: sourcePos)
    }

    private func timelineTime(forSourcePos sourcePos: Double) -> Double {
        guard let project else { return 0 }
        var offset = 0.0
        for (index, clip) in project.videoClips.enumerated() {
            if index == activeClipIndex {
                return offset + max(0, sourcePos - clip.inPoint)
            }
            offset += clip.duration
        }
        return 0
    }

    func togglePlay() {
        if isPlaying {
            player.pause()
        } else {
            player.play()
        }
        isPlaying.toggle()
    }

    func seek(toTimelineTime t: Double) {
        guard let project, !project.videoClips.isEmpty else { return }
        var offset = 0.0
        for (index, clip) in project.videoClips.enumerated() {
            let isLast = index == project.videoClips.count - 1
            if (offset <= t && t <= offset + clip.duration) || isLast {
                let local = max(0, min(clip.duration, t - offset))
                activeClipIndex = index
                player.seek(to: CMTime(seconds: clip.inPoint + local, preferredTimescale: 600))
                playheadTime = t
                return
            }
            offset += clip.duration
        }
    }
}

import SwiftUI

/// Hand-rolled, Canvas-based timeline: a video track (contiguous clips,
/// edge-drag to trim) plus stacked audio-clip lanes (drag to move, edge-drag
/// to trim). Mirrors the desktop app's paint-based `timeline_widget.py`.
struct TimelineView: View {
    enum ClipKind { case video, audio }

    @ObservedObject var project: EditorProject
    var playhead: Double
    var pxPerSecond: Double
    @Binding var selectedClipID: String?
    @Binding var selectedClipKind: ClipKind?
    var onSeek: (Double) -> Void
    var onProjectChanged: () -> Void

    @State private var waveformCache: [String: [Float]] = [:]
    @State private var dragState: DragState?

    private let labelWidth: CGFloat = 90
    private let rulerHeight: CGFloat = 24
    private let videoTrackHeight: CGFloat = 56
    private let audioLaneHeight: CGFloat = 40
    private let laneGap: CGFloat = 4
    private let edgeGrabWidth: CGFloat = 12

    private enum HitZone { case left, right, body }

    private struct DragState {
        enum Kind { case trimLeft, trimRight, move, seek }
        var kind: Kind
        var clipKind: ClipKind
        var clipID: String
        var startX: CGFloat
        var originIn: Double = 0
        var originOut: Double = 0
        var originStart: Double = 0
    }

    private var totalDuration: Double {
        let videoDur = project.videoClips.reduce(0.0) { $0 + $1.duration }
        let audioEnd = project.audioClips.map { $0.timelineStart + ($0.duration ?? 0) }.max() ?? 0
        return max(videoDur, audioEnd, 1)
    }

    private func audioLanes() -> [[AudioClip]] {
        var lanes: [[AudioClip]] = []
        let sorted = project.audioClips.sorted { $0.timelineStart < $1.timelineStart }
        for clip in sorted {
            var placed = false
            for idx in lanes.indices {
                if let last = lanes[idx].last, last.timelineStart + (last.duration ?? 1) <= clip.timelineStart {
                    lanes[idx].append(clip)
                    placed = true
                    break
                }
            }
            if !placed { lanes.append([clip]) }
        }
        return lanes.isEmpty ? [[]] : lanes
    }

    private var canvasSize: CGSize {
        let lanes = audioLanes()
        let width = x(for: totalDuration) + 60
        let height = rulerHeight + videoTrackHeight + laneGap
            + CGFloat(lanes.count) * (audioLaneHeight + laneGap) + 10
        return CGSize(width: width, height: height)
    }

    private func x(for time: Double) -> CGFloat { labelWidth + CGFloat(time) * pxPerSecond }
    private func time(for x: CGFloat) -> Double { max(0, Double((x - labelWidth) / pxPerSecond)) }

    private func laneRect(_ index: Int) -> CGRect {
        let y = rulerHeight + videoTrackHeight + laneGap + CGFloat(index) * (audioLaneHeight + laneGap)
        return CGRect(x: labelWidth, y: y, width: canvasSize.width - labelWidth, height: audioLaneHeight)
    }

    var body: some View {
        let lanes = audioLanes()
        let size = canvasSize

        Canvas { context, _ in
            drawRuler(context: context)
            drawVideoTrack(context: context)
            drawAudioLanes(context: context, lanes: lanes)
            drawPlayhead(context: context)
        }
        .frame(width: size.width, height: size.height)
        .background(Color(red: 0.12, green: 0.12, blue: 0.13))
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in handleDragChanged(value, lanes: lanes) }
                .onEnded { _ in handleDragEnded() }
        )
        .task { loadMissingWaveforms() }
        .onChange(of: project.audioClips.count) { _ in loadMissingWaveforms() }
    }

    // MARK: - Drawing

    private func drawRuler(context: GraphicsContext) {
        let rect = CGRect(x: 0, y: 0, width: canvasSize.width, height: rulerHeight)
        context.fill(Path(rect), with: .color(Color(red: 0.08, green: 0.08, blue: 0.09)))
        let step: Double = pxPerSecond > 25 ? 1.0 : 5.0
        var t = 0.0
        while t <= totalDuration + step {
            let xp = x(for: t)
            var tick = Path()
            tick.move(to: CGPoint(x: xp, y: rulerHeight - 6))
            tick.addLine(to: CGPoint(x: xp, y: rulerHeight))
            context.stroke(tick, with: .color(.gray))
            context.draw(Text("\(Int(t))s").font(.system(size: 9)).foregroundColor(.gray), at: CGPoint(x: xp + 10, y: rulerHeight - 9))
            t += step
        }
        context.draw(Text("Video").font(.caption2).foregroundColor(.gray), at: CGPoint(x: 24, y: 12))
    }

    private func drawVideoTrack(context: GraphicsContext) {
        let rect = CGRect(x: labelWidth, y: rulerHeight, width: canvasSize.width - labelWidth, height: videoTrackHeight)
        context.fill(Path(rect), with: .color(Color(red: 0.18, green: 0.18, blue: 0.2)))
        var offset = 0.0
        for clip in project.videoClips {
            let x0 = x(for: offset)
            let x1 = x(for: offset + clip.duration)
            let block = CGRect(x: x0, y: rect.minY + 2, width: max(2, x1 - x0), height: rect.height - 4)
            let isSelected = selectedClipID == clip.id && selectedClipKind == .video
            let color = isSelected ? Color(red: 0.35, green: 0.55, blue: 0.86) : Color(red: 0.31, green: 0.47, blue: 0.35)
            let path = Path(roundedRect: block, cornerRadius: 4)
            context.fill(path, with: .color(color))
            context.stroke(path, with: .color(.black), lineWidth: 1)
            context.draw(
                Text(String(format: "%.1fs", clip.duration)).font(.caption2).foregroundColor(.white),
                at: CGPoint(x: block.minX + 26, y: block.midY)
            )
            offset += clip.duration
        }
    }

    private func drawAudioLanes(context: GraphicsContext, lanes: [[AudioClip]]) {
        for (idx, lane) in lanes.enumerated() {
            let rect = laneRect(idx)
            context.fill(Path(rect), with: .color(Color(red: 0.15, green: 0.15, blue: 0.17)))
            if idx == 0 {
                context.draw(Text("Ses").font(.caption2).foregroundColor(.gray), at: CGPoint(x: 24, y: rect.minY + 12))
            }
            for clip in lane {
                let dur = clip.duration ?? 1
                let x0 = x(for: clip.timelineStart)
                let x1 = x(for: clip.timelineStart + dur)
                let block = CGRect(x: x0, y: rect.minY + 2, width: max(2, x1 - x0), height: rect.height - 4)
                let isSelected = selectedClipID == clip.id && selectedClipKind == .audio
                let color = isSelected ? Color(red: 0.78, green: 0.59, blue: 0.24) : Color(red: 0.63, green: 0.43, blue: 0.16)
                let path = Path(roundedRect: block, cornerRadius: 4)
                context.fill(path, with: .color(color))
                context.stroke(path, with: .color(.black), lineWidth: 1)
                if let peaks = waveformCache[clip.id] {
                    drawWaveform(context: context, rect: block, peaks: peaks)
                }
                context.draw(
                    Text(clip.name).font(.system(size: 9)).foregroundColor(.black),
                    at: CGPoint(x: block.minX + 30, y: block.minY + 8)
                )
            }
        }
    }

    private func drawWaveform(context: GraphicsContext, rect: CGRect, peaks: [Float]) {
        guard !peaks.isEmpty else { return }
        var path = Path()
        let midY = rect.midY
        let halfH = rect.height / 2 - 3
        let n = peaks.count
        for (i, peak) in peaks.enumerated() {
            let xp = rect.minX + CGFloat(i) / CGFloat(n) * rect.width
            let h = CGFloat(peak) * halfH
            path.move(to: CGPoint(x: xp, y: midY - h))
            path.addLine(to: CGPoint(x: xp, y: midY + h))
        }
        context.stroke(path, with: .color(.black.opacity(0.5)), lineWidth: 1)
    }

    private func drawPlayhead(context: GraphicsContext) {
        let xp = x(for: playhead)
        var path = Path()
        path.move(to: CGPoint(x: xp, y: 0))
        path.addLine(to: CGPoint(x: xp, y: canvasSize.height))
        context.stroke(path, with: .color(.red), lineWidth: 2)
    }

    // MARK: - Hit testing

    private func hitVideoClip(at point: CGPoint) -> (clip: VideoClip, zone: HitZone)? {
        let rect = CGRect(x: labelWidth, y: rulerHeight, width: canvasSize.width - labelWidth, height: videoTrackHeight)
        guard rect.minY <= point.y, point.y <= rect.maxY else { return nil }
        var offset = 0.0
        for clip in project.videoClips {
            let x0 = x(for: offset)
            let x1 = x(for: offset + clip.duration)
            if abs(point.x - x0) <= edgeGrabWidth { return (clip, .left) }
            if abs(point.x - x1) <= edgeGrabWidth { return (clip, .right) }
            if point.x >= x0 && point.x <= x1 { return (clip, .body) }
            offset += clip.duration
        }
        return nil
    }

    private func hitAudioClip(at point: CGPoint, lanes: [[AudioClip]]) -> (clip: AudioClip, zone: HitZone)? {
        for idx in lanes.indices {
            let rect = laneRect(idx)
            guard rect.minY <= point.y, point.y <= rect.maxY else { continue }
            for clip in lanes[idx] {
                let dur = clip.duration ?? 1
                let x0 = x(for: clip.timelineStart)
                let x1 = x(for: clip.timelineStart + dur)
                if abs(point.x - x0) <= edgeGrabWidth { return (clip, .left) }
                if abs(point.x - x1) <= edgeGrabWidth { return (clip, .right) }
                if point.x >= x0 && point.x <= x1 { return (clip, .body) }
            }
        }
        return nil
    }

    // MARK: - Gestures

    private func handleDragChanged(_ value: DragGesture.Value, lanes: [[AudioClip]]) {
        if dragState == nil {
            let loc = value.startLocation
            if loc.y <= rulerHeight {
                dragState = DragState(kind: .seek, clipKind: .video, clipID: "", startX: loc.x)
            } else if let hit = hitVideoClip(at: loc) {
                selectedClipKind = .video
                selectedClipID = hit.clip.id
                switch hit.zone {
                case .body:
                    dragState = DragState(kind: .seek, clipKind: .video, clipID: hit.clip.id, startX: loc.x)
                case .left, .right:
                    dragState = DragState(
                        kind: hit.zone == .left ? .trimLeft : .trimRight, clipKind: .video, clipID: hit.clip.id,
                        startX: loc.x, originIn: hit.clip.inPoint, originOut: hit.clip.outPoint
                    )
                }
            } else if let hit = hitAudioClip(at: loc, lanes: lanes) {
                selectedClipKind = .audio
                selectedClipID = hit.clip.id
                switch hit.zone {
                case .body:
                    dragState = DragState(kind: .move, clipKind: .audio, clipID: hit.clip.id, startX: loc.x, originStart: hit.clip.timelineStart)
                case .left, .right:
                    dragState = DragState(
                        kind: hit.zone == .left ? .trimLeft : .trimRight, clipKind: .audio, clipID: hit.clip.id,
                        startX: loc.x, originIn: hit.clip.inPoint, originOut: hit.clip.outPoint ?? 0, originStart: hit.clip.timelineStart
                    )
                }
            } else {
                selectedClipID = nil
                selectedClipKind = nil
                return
            }
        }

        guard let drag = dragState else { return }
        let dt = Double(value.location.x - drag.startX) / pxPerSecond

        switch drag.kind {
        case .seek:
            onSeek(time(for: value.location.x))

        case .trimLeft:
            if drag.clipKind == .video, let idx = project.videoClips.firstIndex(where: { $0.id == drag.clipID }) {
                project.videoClips[idx].inPoint = min(drag.originOut - 0.1, max(0, drag.originIn + dt))
            } else if drag.clipKind == .audio, let idx = project.audioClips.firstIndex(where: { $0.id == drag.clipID }) {
                let upperBound = (project.audioClips[idx].outPoint ?? drag.originOut) - 0.1
                let newIn = min(upperBound, max(0, drag.originIn + dt))
                project.audioClips[idx].inPoint = newIn
                project.audioClips[idx].timelineStart = max(0, drag.originStart + dt)
            }

        case .trimRight:
            if drag.clipKind == .video, let idx = project.videoClips.firstIndex(where: { $0.id == drag.clipID }) {
                project.videoClips[idx].outPoint = max(drag.originIn + 0.1, drag.originOut + dt)
            } else if drag.clipKind == .audio, let idx = project.audioClips.firstIndex(where: { $0.id == drag.clipID }) {
                project.audioClips[idx].outPoint = max(drag.originIn + 0.1, drag.originOut + dt)
            }

        case .move:
            if let idx = project.audioClips.firstIndex(where: { $0.id == drag.clipID }) {
                project.audioClips[idx].timelineStart = max(0, drag.originStart + dt)
            }
        }
    }

    private func handleDragEnded() {
        if let drag = dragState, drag.kind != .seek {
            onProjectChanged()
        }
        dragState = nil
    }

    // MARK: - Waveforms

    private func loadMissingWaveforms() {
        for clip in project.audioClips where waveformCache[clip.id] == nil {
            let url = URL(fileURLWithPath: clip.sourcePath)
            let clipID = clip.id
            Task {
                if let peaks = try? await MediaEngine.generateWaveformPeaks(url: url, numPeaks: 200) {
                    await MainActor.run { waveformCache[clipID] = peaks }
                }
            }
        }
    }
}

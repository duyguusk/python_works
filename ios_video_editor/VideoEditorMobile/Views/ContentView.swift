import SwiftUI
import AVKit
import PhotosUI

struct ContentView: View {
    @StateObject private var project = EditorProject()
    @StateObject private var playerVM = PlayerViewModel()
    @StateObject private var recorder = AudioRecorder()

    @State private var selectedVideoItem: PhotosPickerItem?
    @State private var showAudioImporter = false
    @State private var showExportOptions = false
    @State private var showShareSheet = false
    @State private var isExporting = false
    @State private var exportedURL: URL?
    @State private var errorMessage: String?
    @State private var statusMessage = "Başlamak için bir video seçin"

    @State private var pxPerSecond: Double = 40
    @State private var selectedClipID: String?
    @State private var selectedClipKind: TimelineView.ClipKind?
    @State private var recordingStartPlayhead: Double = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VideoPlayer(player: playerVM.player)
                    .frame(minHeight: 220, maxHeight: 320)
                    .background(Color.black)

                transportRow
                editRow

                ScrollView([.horizontal, .vertical]) {
                    TimelineView(
                        project: project,
                        playhead: playerVM.playheadTime,
                        pxPerSecond: pxPerSecond,
                        selectedClipID: $selectedClipID,
                        selectedClipKind: $selectedClipKind,
                        onSeek: { t in playerVM.seek(toTimelineTime: t) },
                        onProjectChanged: { project.objectWillChange.send() }
                    )
                    .padding(.vertical, 4)
                }
                .frame(minHeight: 180)
                .background(Color(red: 0.08, green: 0.08, blue: 0.09))

                Text(statusMessage)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, 6)
            }
            .navigationTitle("Video Editor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    PhotosPicker(selection: $selectedVideoItem, matching: .videos) {
                        Label("Video Seç", systemImage: "video.badge.plus")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showExportOptions = true
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                    .disabled(project.videoClips.isEmpty || isExporting)
                }
            }
        }
        .onChange(of: selectedVideoItem) { _ in handlePickedVideo() }
        .fileImporter(isPresented: $showAudioImporter, allowedContentTypes: [.audio]) { result in
            handlePickedAudio(result)
        }
        .sheet(isPresented: $showExportOptions) {
            ExportOptionsView { mode in
                Task { await runExport(mode: mode) }
            }
        }
        .sheet(isPresented: $showShareSheet) {
            if let exportedURL {
                ShareSheet(activityItems: [exportedURL])
            }
        }
        .overlay {
            if isExporting {
                ZStack {
                    Color.black.opacity(0.4).ignoresSafeArea()
                    ProgressView("Video işleniyor...")
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .alert("Hata", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("Tamam", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Transport / edit rows

    private var transportRow: some View {
        HStack {
            Button {
                playerVM.togglePlay()
            } label: {
                Image(systemName: playerVM.isPlaying ? "pause.fill" : "play.fill")
            }
            .disabled(project.videoClips.isEmpty)

            Button {
                Task { await toggleRecording() }
            } label: {
                Label(recorder.isRecording ? "Kaydı Durdur" : "Ses Kaydet", systemImage: recorder.isRecording ? "stop.circle.fill" : "mic.circle")
                    .foregroundColor(recorder.isRecording ? .red : .accentColor)
            }
            .disabled(project.videoClips.isEmpty)

            Spacer()

            Text(timeString(playerVM.playheadTime) + " / " + timeString(timelineTotalDuration))
                .font(.system(.footnote, design: .monospaced))

            Slider(value: $pxPerSecond, in: 5...200)
                .frame(width: 100)
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    private var editRow: some View {
        HStack {
            Button("Böl") { splitAtPlayhead() }
                .disabled(selectedClipKind != .video || selectedClipID == nil)

            Button("Sil", role: .destructive) { deleteSelected() }
                .disabled(selectedClipID == nil)

            Button {
                showAudioImporter = true
            } label: {
                Label("Ses Ekle", systemImage: "waveform.badge.plus")
            }
            .disabled(project.videoClips.isEmpty)

            Spacer()
        }
        .padding(.horizontal)
        .padding(.bottom, 4)
    }

    private var timelineTotalDuration: Double {
        let videoDur = project.videoClips.reduce(0.0) { $0 + $1.duration }
        let audioEnd = project.audioClips.map { $0.timelineStart + ($0.duration ?? 0) }.max() ?? 0
        return max(videoDur, audioEnd)
    }

    private func timeString(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    // MARK: - Video import

    private func handlePickedVideo() {
        guard let item = selectedVideoItem else { return }
        Task {
            do {
                guard let movie = try await item.loadTransferable(type: Movie.self) else { return }
                let info = try await MediaEngine.probe(url: movie.url)
                project.loadSource(path: movie.url.path, duration: info.duration)
                playerVM.attach(project: project)
                playerVM.loadSource(url: movie.url)
                selectedClipID = nil
                selectedClipKind = nil
                statusMessage = "Yüklendi: \(info.width)x\(info.height), \(String(format: "%.1f", info.fps))fps, \(String(format: "%.1f", info.duration))s"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Audio import

    private func handlePickedAudio(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let url):
            Task {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    let dir = URL.documentsDirectory.appending(path: "ImportedAudio", directoryHint: .isDirectory)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let dest = dir.appending(path: "\(UUID().uuidString)-\(url.lastPathComponent)")
                    try FileManager.default.copyItem(at: url, to: dest)
                    let info = try await MediaEngine.probe(url: dest)
                    project.addAudioClip(path: dest.path, timelineStart: playerVM.playheadTime, duration: info.duration, name: url.lastPathComponent)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Editing

    private func splitAtPlayhead() {
        guard selectedClipKind == .video, let id = selectedClipID else { return }
        do {
            try project.splitClip(id: id, atTimelineTime: playerVM.playheadTime)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteSelected() {
        guard let id = selectedClipID else { return }
        do {
            if selectedClipKind == .video {
                guard project.videoClips.count > 1 else {
                    errorMessage = "Son video klibi silinemez."
                    return
                }
                try project.deleteClip(id: id)
            } else {
                try project.removeAudioClip(id: id)
            }
            selectedClipID = nil
            selectedClipKind = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Voiceover recording

    private func toggleRecording() async {
        if recorder.isRecording {
            let url = recorder.stop()
            playerVM.player.isMuted = false
            playerVM.player.pause()
            playerVM.isPlaying = false
            if let url {
                do {
                    let info = try await MediaEngine.probe(url: url)
                    project.addAudioClip(path: url.path, timelineStart: recordingStartPlayhead, duration: info.duration, name: "Seslendirme")
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        } else {
            let granted = await recorder.requestPermission()
            guard granted else {
                errorMessage = "Ses kaydı için mikrofon izni gerekiyor. Ayarlar'dan izin verebilirsiniz."
                return
            }
            recordingStartPlayhead = playerVM.playheadTime
            do {
                _ = try recorder.start()
                playerVM.player.isMuted = true
                playerVM.player.play()
                playerVM.isPlaying = true
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Export

    private func runExport(mode: ExportMode) async {
        isExporting = true
        defer { isExporting = false }
        playerVM.player.pause()
        playerVM.isPlaying = false

        let outURL = URL.documentsDirectory.appending(path: "export-\(Int(Date().timeIntervalSince1970)).mp4")
        do {
            try await MediaEngine.export(project: project, mode: mode, to: outURL)
            exportedURL = outURL
            showShareSheet = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

#Preview {
    ContentView()
}

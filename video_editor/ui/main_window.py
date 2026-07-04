from __future__ import annotations

import time
from pathlib import Path

from PySide6.QtCore import Qt, QUrl, QThread, Signal, Slot
from PySide6.QtGui import QAction, QKeySequence
from PySide6.QtMultimedia import QMediaPlayer, QAudioOutput
from PySide6.QtMultimediaWidgets import QVideoWidget
from PySide6.QtWidgets import (
    QMainWindow, QWidget, QVBoxLayout, QHBoxLayout, QPushButton, QLabel,
    QSlider, QFileDialog, QMessageBox, QToolBar, QScrollArea, QComboBox,
    QDialog, QDialogButtonBox, QProgressDialog,
)

from editor.project import Project
from editor.recorder import AudioRecorder
from editor import ffmpeg_utils
from ui.timeline_widget import TimelineWidget

APP_DIR = Path.home() / ".video_editor"
RECORDINGS_DIR = APP_DIR / "recordings"


def fmt_time(seconds: float) -> str:
    seconds = max(0.0, seconds)
    m, s = divmod(int(seconds), 60)
    h, m = divmod(m, 60)
    return f"{h:02d}:{m:02d}:{s:02d}" if h else f"{m:02d}:{s:02d}"


class ExportWorker(QThread):
    finished_ok = Signal(str)
    failed = Signal(str)

    def __init__(self, project: Project, output_path: str, mode: str):
        super().__init__()
        self.project = project
        self.output_path = output_path
        self.mode = mode

    def run(self):
        try:
            self.project.export(self.output_path, mode=self.mode)
            self.finished_ok.emit(self.output_path)
        except Exception as exc:  # noqa: BLE001
            self.failed.emit(str(exc))


class MainWindow(QMainWindow):
    def __init__(self):
        super().__init__()
        self.setWindowTitle("Video Editor")
        self.resize(1100, 720)

        self.project = Project()
        self._active_clip_idx = 0
        self._suppress_seek_signal = False
        self._recorder: AudioRecorder | None = None
        self._recording_started_at_playhead = 0.0

        self._build_media_player()
        self._build_ui()
        self._build_actions()

    # ---- setup --------------------------------------------------------

    def _build_media_player(self):
        self.video_widget = QVideoWidget()
        self.audio_output = QAudioOutput()
        self.player = QMediaPlayer()
        self.player.setVideoOutput(self.video_widget)
        self.player.setAudioOutput(self.audio_output)
        self.player.positionChanged.connect(self._on_position_changed)
        self.player.playbackStateChanged.connect(self._on_playback_state_changed)

    def _build_ui(self):
        central = QWidget()
        layout = QVBoxLayout(central)

        layout.addWidget(self.video_widget, stretch=3)

        transport = QHBoxLayout()
        self.play_btn = QPushButton("Oynat")
        self.play_btn.clicked.connect(self._toggle_play)
        transport.addWidget(self.play_btn)

        self.record_btn = QPushButton("Ses Kaydet (Voiceover)")
        self.record_btn.setCheckable(True)
        self.record_btn.toggled.connect(self._toggle_record)
        transport.addWidget(self.record_btn)

        self.time_label = QLabel("00:00 / 00:00")
        transport.addWidget(self.time_label)

        transport.addStretch()
        transport.addWidget(QLabel("Zoom"))
        self.zoom_slider = QSlider(Qt.Horizontal)
        self.zoom_slider.setRange(5, 200)
        self.zoom_slider.setValue(40)
        self.zoom_slider.valueChanged.connect(lambda v: self.timeline.set_zoom(float(v)))
        self.zoom_slider.setMaximumWidth(150)
        transport.addWidget(self.zoom_slider)
        layout.addLayout(transport)

        edit_row = QHBoxLayout()
        self.split_btn = QPushButton("Böl (Split)")
        self.split_btn.clicked.connect(self._split_at_playhead)
        edit_row.addWidget(self.split_btn)

        self.delete_btn = QPushButton("Sil (Delete)")
        self.delete_btn.clicked.connect(self._delete_selected)
        edit_row.addWidget(self.delete_btn)

        self.import_audio_btn = QPushButton("Ses Dosyası Ekle")
        self.import_audio_btn.clicked.connect(self._import_audio)
        edit_row.addWidget(self.import_audio_btn)

        edit_row.addStretch()
        layout.addLayout(edit_row)

        self.timeline = TimelineWidget(self.project)
        self.timeline.seek_requested.connect(self._seek_timeline)
        self.timeline.project_changed.connect(self._on_project_changed)

        scroll = QScrollArea()
        scroll.setWidget(self.timeline)
        scroll.setWidgetResizable(True)
        scroll.setMinimumHeight(220)
        layout.addWidget(scroll, stretch=1)

        self.setCentralWidget(central)
        self.statusBar().showMessage("Bir video açarak başlayın: Dosya > Video Aç")

    def _build_actions(self):
        toolbar = QToolBar("Ana")
        self.addToolBar(toolbar)

        open_action = QAction("Video Aç", self)
        open_action.triggered.connect(self._open_video)
        toolbar.addAction(open_action)

        save_action = QAction("Projeyi Kaydet", self)
        save_action.triggered.connect(self._save_project)
        toolbar.addAction(save_action)

        load_action = QAction("Projeyi Aç", self)
        load_action.triggered.connect(self._load_project)
        toolbar.addAction(load_action)

        export_action = QAction("Dışa Aktar (Export)", self)
        export_action.setShortcut(QKeySequence("Ctrl+E"))
        export_action.triggered.connect(self._export)
        toolbar.addAction(export_action)

    # ---- video source / playback -------------------------------------------

    def _open_video(self):
        path, _ = QFileDialog.getOpenFileName(
            self, "Video Aç", "", "Video Dosyaları (*.mp4 *.mov *.mkv *.avi *.webm);;Tüm Dosyalar (*)"
        )
        if not path:
            return
        try:
            info = self.project.load_source(path)
        except ffmpeg_utils.FFmpegError as exc:
            QMessageBox.critical(self, "Hata", str(exc))
            return
        self.player.setSource(QUrl.fromLocalFile(path))
        self._active_clip_idx = 0
        self.timeline.update()
        self.statusBar().showMessage(
            f"Yüklendi: {Path(path).name} ({info.width}x{info.height}, {info.fps:.1f}fps, {info.duration:.1f}s)"
        )

    def _current_clip(self):
        if not self.project.video_clips:
            return None
        idx = min(self._active_clip_idx, len(self.project.video_clips) - 1)
        return self.project.video_clips[idx]

    def _timeline_time_for_source_pos(self, source_pos_sec: float) -> float:
        offset = 0.0
        for idx, clip in enumerate(self.project.video_clips):
            if idx == self._active_clip_idx:
                return offset + max(0.0, source_pos_sec - clip.in_point)
            offset += clip.duration
        return 0.0

    @Slot(int)
    def _on_position_changed(self, pos_ms: int):
        clip = self._current_clip()
        if not clip:
            return
        pos_sec = pos_ms / 1000.0

        if pos_sec >= clip.out_point - 0.03:
            if self._active_clip_idx + 1 < len(self.project.video_clips):
                self._active_clip_idx += 1
                next_clip = self.project.video_clips[self._active_clip_idx]
                self.player.setPosition(int(next_clip.in_point * 1000))
            else:
                self.player.pause()

        t = self._timeline_time_for_source_pos(pos_sec)
        self.timeline.set_playhead(t)
        total = self.timeline.total_duration()
        self.time_label.setText(f"{fmt_time(t)} / {fmt_time(total)}")

    @Slot()
    def _on_playback_state_changed(self):
        playing = self.player.playbackState() == QMediaPlayer.PlayingState
        self.play_btn.setText("Duraklat" if playing else "Oynat")

    def _toggle_play(self):
        if self.player.playbackState() == QMediaPlayer.PlayingState:
            self.player.pause()
        else:
            self.player.play()

    def _timeline_to_source(self, t: float):
        offset = 0.0
        for idx, clip in enumerate(self.project.video_clips):
            if offset <= t <= offset + clip.duration or idx == len(self.project.video_clips) - 1:
                local = max(0.0, min(clip.duration, t - offset))
                return idx, clip.in_point + local
            offset += clip.duration
        return 0, 0.0

    def _seek_timeline(self, t: float):
        if not self.project.video_clips:
            return
        idx, source_pos = self._timeline_to_source(t)
        self._active_clip_idx = idx
        self.player.setPosition(int(source_pos * 1000))

    # ---- editing actions -------------------------------------------------

    def _split_at_playhead(self):
        if self.timeline.selected_kind != "video" or not self.timeline.selected_id:
            QMessageBox.information(self, "Böl", "Önce bölmek istediğiniz video klibini seçin.")
            return
        try:
            self.project.split_clip(self.timeline.selected_id, self.timeline.playhead)
        except ValueError as exc:
            QMessageBox.warning(self, "Böl", str(exc))
            return
        self._on_project_changed()

    def _delete_selected(self):
        if not self.timeline.selected_id:
            return
        try:
            if self.timeline.selected_kind == "video":
                if len(self.project.video_clips) <= 1:
                    QMessageBox.information(self, "Sil", "Son video klibi silinemez.")
                    return
                self.project.delete_clip(self.timeline.selected_id)
            else:
                self.project.remove_audio_clip(self.timeline.selected_id)
        except KeyError:
            pass
        self.timeline.selected_id = None
        self._on_project_changed()

    def _import_audio(self):
        path, _ = QFileDialog.getOpenFileName(
            self, "Ses Dosyası Ekle", "", "Ses Dosyaları (*.mp3 *.wav *.m4a *.aac *.flac);;Tüm Dosyalar (*)"
        )
        if not path:
            return
        try:
            self.project.add_audio_clip(path, timeline_start=self.timeline.playhead)
        except ffmpeg_utils.FFmpegError as exc:
            QMessageBox.critical(self, "Hata", str(exc))
            return
        self._on_project_changed()

    def _on_project_changed(self):
        self.timeline._waveform_cache.clear()
        self.timeline.update()
        total = self.timeline.total_duration()
        self.time_label.setText(f"{fmt_time(self.timeline.playhead)} / {fmt_time(total)}")

    # ---- voiceover recording --------------------------------------------

    def _toggle_record(self, checked: bool):
        if checked:
            if not self.project.video_clips:
                QMessageBox.information(self, "Kayıt", "Önce bir video açın.")
                self.record_btn.setChecked(False)
                return
            RECORDINGS_DIR.mkdir(parents=True, exist_ok=True)
            out_path = RECORDINGS_DIR / f"rec_{int(time.time())}.wav"
            self._recording_started_at_playhead = self.timeline.playhead
            self._recorder = AudioRecorder(str(out_path))
            try:
                self._recorder.start()
            except Exception as exc:  # noqa: BLE001
                QMessageBox.critical(self, "Kayıt Hatası", str(exc))
                self.record_btn.setChecked(False)
                self._recorder = None
                return
            self.player.play()
            self.record_btn.setText("Kaydı Durdur")
            self.statusBar().showMessage("Ses kaydediliyor... (mikrofonunuzdan)")
        else:
            if self._recorder:
                path = self._recorder.stop()
                self.player.pause()
                try:
                    self.project.add_audio_clip(
                        path,
                        timeline_start=self._recording_started_at_playhead,
                        name=Path(path).name,
                    )
                except ffmpeg_utils.FFmpegError as exc:
                    QMessageBox.critical(self, "Hata", str(exc))
                self._recorder = None
                self._on_project_changed()
            self.record_btn.setText("Ses Kaydet (Voiceover)")
            self.statusBar().showMessage("Kayıt eklendi.")

    # ---- save / load / export --------------------------------------------

    def _save_project(self):
        path, _ = QFileDialog.getSaveFileName(self, "Projeyi Kaydet", "project.json", "Proje (*.json)")
        if not path:
            return
        self.project.save(path)
        self.statusBar().showMessage(f"Proje kaydedildi: {path}")

    def _load_project(self):
        path, _ = QFileDialog.getOpenFileName(self, "Projeyi Aç", "", "Proje (*.json)")
        if not path:
            return
        self.project = Project.load(path)
        self.timeline.project = self.project
        self._active_clip_idx = 0
        if self.project.source_path:
            self.player.setSource(QUrl.fromLocalFile(self.project.source_path))
        self._on_project_changed()

    def _export(self):
        if not self.project.video_clips:
            QMessageBox.information(self, "Export", "Önce bir video açın.")
            return

        dialog = ExportOptionsDialog(self)
        if dialog.exec() != QDialog.Accepted:
            return
        mode = dialog.selected_mode()

        out_path, _ = QFileDialog.getSaveFileName(self, "Dışa Aktar", "export.mp4", "MP4 (*.mp4)")
        if not out_path:
            return

        self.player.pause()
        self._progress = QProgressDialog("Video işleniyor (ffmpeg)...", None, 0, 0, self)
        self._progress.setWindowModality(Qt.WindowModal)
        self._progress.setCancelButton(None)
        self._progress.show()

        self._worker = ExportWorker(self.project, out_path, mode)
        self._worker.finished_ok.connect(self._on_export_done)
        self._worker.failed.connect(self._on_export_failed)
        self._worker.start()

    def _on_export_done(self, out_path: str):
        self._progress.close()
        QMessageBox.information(self, "Tamamlandı", f"Video dışa aktarıldı:\n{out_path}")

    def _on_export_failed(self, message: str):
        self._progress.close()
        QMessageBox.critical(self, "Export Hatası", message)


class ExportOptionsDialog(QDialog):
    def __init__(self, parent=None):
        super().__init__(parent)
        self.setWindowTitle("Export Ayarları")
        layout = QVBoxLayout(self)
        layout.addWidget(QLabel(
            "Kalite modu:\n"
            "- Precise (önerilen): kesim noktaları tam, kalite kaybı gözle görülmez (CRF 16)\n"
            "- Copy (en hızlı): bit-eksakt kopya, kesim en yakın keyframe'e yapışır"
        ))
        self.combo = QComboBox()
        self.combo.addItem("Precise (yüksek kalite, tam kesim)", "precise")
        self.combo.addItem("Copy (en hızlı, keyframe'e yapışır)", "copy")
        layout.addWidget(self.combo)

        buttons = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
        buttons.accepted.connect(self.accept)
        buttons.rejected.connect(self.reject)
        layout.addWidget(buttons)

    def selected_mode(self) -> str:
        return self.combo.currentData()

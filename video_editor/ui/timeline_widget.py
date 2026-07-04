"""A hand-rolled, paint-based timeline: a video track (contiguous clips,
edge-drag to trim) plus stacked audio-clip lanes (drag to move, edge-drag to
trim). No external canvas/graphics-scene dependency, just QWidget painting
and mouse events -- keeps hit-testing and undo-free "commit on release"
semantics easy to reason about.
"""
from __future__ import annotations

from dataclasses import dataclass

from PySide6.QtCore import Qt, Signal, QRectF
from PySide6.QtGui import QPainter, QColor, QPen, QBrush, QLinearGradient, QMouseEvent, QPaintEvent
from PySide6.QtWidgets import QWidget

from editor.project import Project
from editor import ffmpeg_utils

TRACK_LABEL_W = 90
RULER_H = 24
VIDEO_TRACK_H = 56
AUDIO_LANE_H = 40
LANE_GAP = 4
EDGE_GRAB_PX = 7


@dataclass
class _Drag:
    kind: str  # "trim-left" | "trim-right" | "move" | "seek"
    clip_kind: str  # "video" | "audio"
    clip_id: str
    start_mouse_x: int
    orig_in: float = 0.0
    orig_out: float = 0.0
    orig_start: float = 0.0


class TimelineWidget(QWidget):
    seek_requested = Signal(float)
    project_changed = Signal()
    selection_changed = Signal(str, str)  # (clip_kind, clip_id)

    def __init__(self, project: Project, parent=None):
        super().__init__(parent)
        self.project = project
        self.px_per_sec = 40.0
        self.playhead = 0.0
        self.selected_kind: str | None = None
        self.selected_id: str | None = None
        self._drag: _Drag | None = None
        self._waveform_cache: dict[str, list[float]] = {}
        self.setMinimumHeight(180)
        self.setMouseTracking(True)
        self.setFocusPolicy(Qt.StrongFocus)

    # ---- helpers ------------------------------------------------------

    def set_zoom(self, px_per_sec: float) -> None:
        self.px_per_sec = max(2.0, px_per_sec)
        self.update()

    def set_playhead(self, seconds: float) -> None:
        self.playhead = max(0.0, seconds)
        self.update()

    def total_duration(self) -> float:
        video_dur = self.project.timeline_duration()
        audio_end = max(
            (c.timeline_start + (c.duration or 0.0) for c in self.project.audio_clips),
            default=0.0,
        )
        return max(video_dur, audio_end, 1.0)

    def x_to_time(self, x: int) -> float:
        return max(0.0, (x - TRACK_LABEL_W) / self.px_per_sec)

    def time_to_x(self, t: float) -> int:
        return int(TRACK_LABEL_W + t * self.px_per_sec)

    def _audio_lanes(self) -> list[list]:
        """Greedy lane assignment so overlapping audio clips stack instead
        of overlapping visually."""
        lanes: list[list] = []
        for clip in sorted(self.project.audio_clips, key=lambda c: c.timeline_start):
            dur = clip.duration or 1.0
            placed = False
            for lane in lanes:
                if lane[-1].timeline_start + (lane[-1].duration or 1.0) <= clip.timeline_start:
                    lane.append(clip)
                    placed = True
                    break
            if not placed:
                lanes.append([clip])
        return lanes or [[]]

    def _video_track_rect(self) -> QRectF:
        return QRectF(TRACK_LABEL_W, RULER_H, max(1, self.width() - TRACK_LABEL_W), VIDEO_TRACK_H)

    def _audio_lane_rect(self, lane_idx: int) -> QRectF:
        y = RULER_H + VIDEO_TRACK_H + LANE_GAP + lane_idx * (AUDIO_LANE_H + LANE_GAP)
        return QRectF(TRACK_LABEL_W, y, max(1, self.width() - TRACK_LABEL_W), AUDIO_LANE_H)

    def _required_height(self) -> int:
        lanes = self._audio_lanes()
        return int(RULER_H + VIDEO_TRACK_H + LANE_GAP + len(lanes) * (AUDIO_LANE_H + LANE_GAP) + 10)

    def _waveform(self, path: str) -> list[float]:
        if path not in self._waveform_cache:
            try:
                self._waveform_cache[path] = ffmpeg_utils.generate_waveform_peaks(path, 400)
            except Exception:
                self._waveform_cache[path] = [0.0] * 400
        return self._waveform_cache[path]

    # ---- painting -------------------------------------------------------

    def paintEvent(self, event: QPaintEvent) -> None:
        needed_h = self._required_height()
        if needed_h != self.minimumHeight():
            self.setMinimumHeight(needed_h)

        p = QPainter(self)
        p.setRenderHint(QPainter.Antialiasing)
        p.fillRect(self.rect(), QColor(30, 30, 34))

        self._draw_ruler(p)
        self._draw_video_track(p)
        self._draw_audio_lanes(p)
        self._draw_playhead(p)
        p.end()

    def _draw_ruler(self, p: QPainter):
        p.fillRect(QRectF(0, 0, self.width(), RULER_H), QColor(20, 20, 24))
        p.setPen(QColor(150, 150, 155))
        total = self.total_duration()
        step = 1.0 if self.px_per_sec > 25 else 5.0
        t = 0.0
        while t <= total + step:
            x = self.time_to_x(t)
            p.drawLine(x, RULER_H - 6, x, RULER_H)
            p.drawText(x + 2, RULER_H - 8, f"{t:.0f}s")
            t += step
        p.setPen(QColor(90, 90, 95))
        p.drawText(4, 16, "Video")

    def _draw_video_track(self, p: QPainter):
        rect = self._video_track_rect()
        p.fillRect(rect, QColor(45, 45, 52))
        offset = 0.0
        for clip in self.project.video_clips:
            x0 = self.time_to_x(offset)
            x1 = self.time_to_x(offset + clip.duration)
            block = QRectF(x0, rect.top() + 2, max(2, x1 - x0), rect.height() - 4)
            grad = QLinearGradient(block.topLeft(), block.bottomLeft())
            if clip.id == self.selected_id and self.selected_kind == "video":
                grad.setColorAt(0, QColor(90, 140, 220))
                grad.setColorAt(1, QColor(60, 100, 180))
            else:
                grad.setColorAt(0, QColor(80, 120, 90))
                grad.setColorAt(1, QColor(55, 90, 65))
            p.fillRect(block, QBrush(grad))
            p.setPen(QPen(QColor(15, 15, 18), 1))
            p.drawRect(block)
            p.setPen(QColor(230, 230, 230))
            label = f"{clip.duration:.1f}s"
            p.drawText(block.adjusted(4, 0, -4, 0), Qt.AlignVCenter | Qt.AlignLeft, label)
            offset += clip.duration

    def _draw_audio_lanes(self, p: QPainter):
        lanes = self._audio_lanes()
        for lane_idx, lane in enumerate(lanes):
            rect = self._audio_lane_rect(lane_idx)
            p.fillRect(rect, QColor(38, 38, 44))
            if lane_idx == 0:
                p.setPen(QColor(90, 90, 95))
                p.drawText(4, int(rect.top() + 16), "Ses")
            for clip in lane:
                dur = clip.duration or 1.0
                x0 = self.time_to_x(clip.timeline_start)
                x1 = self.time_to_x(clip.timeline_start + dur)
                block = QRectF(x0, rect.top() + 2, max(2, x1 - x0), rect.height() - 4)
                color = QColor(200, 150, 60) if clip.id == self.selected_id and self.selected_kind == "audio" else QColor(160, 110, 40)
                p.fillRect(block, color)
                p.setPen(QPen(QColor(15, 15, 18), 1))
                p.drawRect(block)
                peaks = self._waveform(clip.source_path)
                self._draw_waveform_in_rect(p, block, peaks)
                p.setPen(QColor(20, 20, 20))
                p.drawText(block.adjusted(4, 0, -4, 0), Qt.AlignTop | Qt.AlignLeft, clip.name)

    def _draw_waveform_in_rect(self, p: QPainter, rect: QRectF, peaks: list[float]):
        if not peaks:
            return
        p.setPen(QPen(QColor(20, 20, 20, 160), 1))
        n = len(peaks)
        w = rect.width()
        mid = rect.center().y()
        half_h = rect.height() / 2 - 3
        for i, peak in enumerate(peaks):
            x = rect.left() + (i / n) * w
            h = peak * half_h
            p.drawLine(int(x), int(mid - h), int(x), int(mid + h))

    def _draw_playhead(self, p: QPainter):
        x = self.time_to_x(self.playhead)
        p.setPen(QPen(QColor(230, 60, 60), 2))
        p.drawLine(x, 0, x, self.height())

    # ---- hit testing ------------------------------------------------------

    def _hit_video_clip(self, x: int, y: int):
        rect = self._video_track_rect()
        if not (rect.top() <= y <= rect.bottom()):
            return None
        offset = 0.0
        for clip in self.project.video_clips:
            x0 = self.time_to_x(offset)
            x1 = self.time_to_x(offset + clip.duration)
            if x0 - EDGE_GRAB_PX <= x <= x0 + EDGE_GRAB_PX:
                return ("trim-left", clip)
            if x1 - EDGE_GRAB_PX <= x <= x1 + EDGE_GRAB_PX:
                return ("trim-right", clip)
            if x0 <= x <= x1:
                return ("body", clip)
            offset += clip.duration
        return None

    def _hit_audio_clip(self, x: int, y: int):
        lanes = self._audio_lanes()
        for lane_idx, lane in enumerate(lanes):
            rect = self._audio_lane_rect(lane_idx)
            if not (rect.top() <= y <= rect.bottom()):
                continue
            for clip in lane:
                dur = clip.duration or 1.0
                x0 = self.time_to_x(clip.timeline_start)
                x1 = self.time_to_x(clip.timeline_start + dur)
                if x0 - EDGE_GRAB_PX <= x <= x0 + EDGE_GRAB_PX:
                    return ("trim-left", clip)
                if x1 - EDGE_GRAB_PX <= x <= x1 + EDGE_GRAB_PX:
                    return ("trim-right", clip)
                if x0 <= x <= x1:
                    return ("body", clip)
        return None

    # ---- mouse events -------------------------------------------------------

    def mousePressEvent(self, event: QMouseEvent) -> None:
        x, y = int(event.position().x()), int(event.position().y())

        if y <= RULER_H:
            t = self.x_to_time(x)
            self.set_playhead(t)
            self.seek_requested.emit(t)
            self._drag = _Drag(kind="seek", clip_kind="", clip_id="", start_mouse_x=x)
            return

        hit = self._hit_video_clip(x, y)
        if hit:
            kind, clip = hit
            self.selected_kind, self.selected_id = "video", clip.id
            self.selection_changed.emit("video", clip.id)
            if kind == "body":
                offset = self.project.clip_timeline_offset(clip.id)
                self.set_playhead(offset + self.x_to_time(x) - self.x_to_time(self.time_to_x(offset)))
                self.seek_requested.emit(self.playhead)
            else:
                self._drag = _Drag(kind, "video", clip.id, x, orig_in=clip.in_point, orig_out=clip.out_point)
            self.update()
            return

        hit = self._hit_audio_clip(x, y)
        if hit:
            kind, clip = hit
            self.selected_kind, self.selected_id = "audio", clip.id
            self.selection_changed.emit("audio", clip.id)
            if kind == "body":
                self._drag = _Drag("move", "audio", clip.id, x, orig_start=clip.timeline_start)
            else:
                self._drag = _Drag(kind, "audio", clip.id, x, orig_in=clip.in_point, orig_out=clip.out_point or 0.0, orig_start=clip.timeline_start)
            self.update()
            return

        self.selected_kind = self.selected_id = None
        self.update()

    def mouseMoveEvent(self, event: QMouseEvent) -> None:
        if not self._drag:
            return
        x = int(event.position().x())
        dt = (x - self._drag.start_mouse_x) / self.px_per_sec

        if self._drag.kind == "seek":
            t = self.x_to_time(x)
            self.set_playhead(t)
            self.seek_requested.emit(t)
            return

        if self._drag.clip_kind == "video":
            clip = next((c for c in self.project.video_clips if c.id == self._drag.clip_id), None)
            if not clip:
                return
            if self._drag.kind == "trim-left":
                new_in = min(self._drag.orig_out - 0.1, max(0.0, self._drag.orig_in + dt))
                clip.in_point = new_in
            elif self._drag.kind == "trim-right":
                new_out = max(self._drag.orig_in + 0.1, self._drag.orig_out + dt)
                clip.out_point = new_out
        else:
            clip = next((c for c in self.project.audio_clips if c.id == self._drag.clip_id), None)
            if not clip:
                return
            if self._drag.kind == "move":
                clip.timeline_start = max(0.0, self._drag.orig_start + dt)
            elif self._drag.kind == "trim-left":
                new_in = min((clip.out_point or 1e9) - 0.1, max(0.0, self._drag.orig_in + dt))
                clip.in_point = new_in
                clip.timeline_start = max(0.0, self._drag.orig_start + dt)
            elif self._drag.kind == "trim-right":
                clip.out_point = max(self._drag.orig_in + 0.1, self._drag.orig_out + dt)

        self.update()

    def mouseReleaseEvent(self, event: QMouseEvent) -> None:
        if self._drag and self._drag.kind != "seek":
            self.project_changed.emit()
        self._drag = None

    def keyPressEvent(self, event) -> None:
        if event.key() in (Qt.Key_Delete, Qt.Key_Backspace) and self.selected_id:
            if self.selected_kind == "video" and len(self.project.video_clips) > 1:
                self.project.delete_clip(self.selected_id)
            elif self.selected_kind == "audio":
                self.project.remove_audio_clip(self.selected_id)
            self.selected_id = None
            self.project_changed.emit()
            self.update()
        else:
            super().keyPressEvent(event)

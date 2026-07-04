"""Timeline data model: a video clip (trimmed in/out of the source file)
plus any number of audio clips (imported files or mic recordings) placed
at arbitrary positions on the timeline.
"""
from __future__ import annotations

import json
import uuid
from dataclasses import dataclass, field, asdict
from pathlib import Path

from . import ffmpeg_utils


@dataclass
class VideoClip:
    source_path: str
    in_point: float  # seconds into the source
    out_point: float  # seconds into the source
    id: str = field(default_factory=lambda: uuid.uuid4().hex[:8])

    @property
    def duration(self) -> float:
        return max(0.0, self.out_point - self.in_point)


@dataclass
class AudioClip:
    source_path: str
    timeline_start: float  # where it sits on the project timeline (seconds)
    in_point: float = 0.0  # trim inside the source audio
    out_point: float | None = None  # None = to the end of the source
    volume: float = 1.0
    name: str = ""
    id: str = field(default_factory=lambda: uuid.uuid4().hex[:8])

    @property
    def duration(self) -> float | None:
        if self.out_point is None:
            return None
        return max(0.0, self.out_point - self.in_point)


class Project:
    """A single video source cut into an ordered sequence of VideoClips,
    with any number of AudioClips (voiceover / music) layered on top.
    """

    def __init__(self, source_path: str | None = None):
        self.source_path = source_path
        self.video_clips: list[VideoClip] = []
        self.audio_clips: list[AudioClip] = []
        self.keep_original_audio: bool = True

    # ---- video clip editing -------------------------------------------------

    def load_source(self, path: str) -> ffmpeg_utils.MediaInfo:
        info = ffmpeg_utils.probe(path)
        self.source_path = path
        self.video_clips = [VideoClip(source_path=path, in_point=0.0, out_point=info.duration)]
        return info

    def timeline_duration(self) -> float:
        return sum(c.duration for c in self.video_clips)

    def clip_timeline_offset(self, clip_id: str) -> float:
        offset = 0.0
        for c in self.video_clips:
            if c.id == clip_id:
                return offset
            offset += c.duration
        raise KeyError(clip_id)

    def split_clip(self, clip_id: str, timeline_time: float) -> None:
        """Split the clip that contains timeline_time into two clips."""
        offset = 0.0
        for idx, c in enumerate(self.video_clips):
            if c.id == clip_id:
                local_time = timeline_time - offset
                if not (0 < local_time < c.duration):
                    raise ValueError("Split point is outside this clip")
                split_at_source = c.in_point + local_time
                first = VideoClip(source_path=c.source_path, in_point=c.in_point, out_point=split_at_source)
                second = VideoClip(source_path=c.source_path, in_point=split_at_source, out_point=c.out_point)
                self.video_clips[idx:idx + 1] = [first, second]
                return
            offset += c.duration
        raise KeyError(clip_id)

    def trim_clip(self, clip_id: str, new_in: float | None = None, new_out: float | None = None) -> None:
        for c in self.video_clips:
            if c.id == clip_id:
                if new_in is not None:
                    c.in_point = max(0.0, new_in)
                if new_out is not None:
                    c.out_point = new_out
                if c.in_point >= c.out_point:
                    raise ValueError("in_point must be before out_point")
                return
        raise KeyError(clip_id)

    def delete_clip(self, clip_id: str) -> None:
        before = len(self.video_clips)
        self.video_clips = [c for c in self.video_clips if c.id != clip_id]
        if len(self.video_clips) == before:
            raise KeyError(clip_id)

    def reorder_clips(self, ordered_ids: list[str]) -> None:
        by_id = {c.id: c for c in self.video_clips}
        if set(ordered_ids) != set(by_id):
            raise ValueError("ordered_ids must match the current clip set exactly")
        self.video_clips = [by_id[i] for i in ordered_ids]

    # ---- audio clips ----------------------------------------------------

    def add_audio_clip(self, path: str, timeline_start: float, volume: float = 1.0, name: str = "") -> AudioClip:
        info = ffmpeg_utils.probe(path)
        clip = AudioClip(
            source_path=path,
            timeline_start=timeline_start,
            in_point=0.0,
            out_point=info.duration,
            volume=volume,
            name=name or Path(path).name,
        )
        self.audio_clips.append(clip)
        return clip

    def remove_audio_clip(self, clip_id: str) -> None:
        before = len(self.audio_clips)
        self.audio_clips = [c for c in self.audio_clips if c.id != clip_id]
        if len(self.audio_clips) == before:
            raise KeyError(clip_id)

    def move_audio_clip(self, clip_id: str, new_timeline_start: float) -> None:
        for c in self.audio_clips:
            if c.id == clip_id:
                c.timeline_start = max(0.0, new_timeline_start)
                return
        raise KeyError(clip_id)

    def set_audio_volume(self, clip_id: str, volume: float) -> None:
        for c in self.audio_clips:
            if c.id == clip_id:
                c.volume = max(0.0, volume)
                return
        raise KeyError(clip_id)

    # ---- persistence ------------------------------------------------------

    def to_dict(self) -> dict:
        return {
            "source_path": self.source_path,
            "keep_original_audio": self.keep_original_audio,
            "video_clips": [asdict(c) for c in self.video_clips],
            "audio_clips": [asdict(c) for c in self.audio_clips],
        }

    @classmethod
    def from_dict(cls, data: dict) -> "Project":
        proj = cls(source_path=data.get("source_path"))
        proj.keep_original_audio = data.get("keep_original_audio", True)
        proj.video_clips = [VideoClip(**c) for c in data.get("video_clips", [])]
        proj.audio_clips = [AudioClip(**c) for c in data.get("audio_clips", [])]
        return proj

    def save(self, path: str) -> None:
        with open(path, "w") as fh:
            json.dump(self.to_dict(), fh, indent=2)

    @classmethod
    def load(cls, path: str) -> "Project":
        with open(path) as fh:
            return cls.from_dict(json.load(fh))

    # ---- export -------------------------------------------------------------

    def export(self, output_path: str, mode: str = "precise", work_dir: str | None = None) -> str:
        """Render the timeline (cut video clips + mixed audio) to output_path.

        mode: "copy" (fast, keyframe-snapped, bit-exact) or "precise"
        (frame-accurate, visually lossless re-encode) for any clip whose
        in/out points require cutting the video stream.
        """
        import tempfile

        if not self.video_clips:
            raise ValueError("Project has no video clips to export")

        work = Path(work_dir) if work_dir else Path(tempfile.mkdtemp(prefix="video_editor_"))
        work.mkdir(parents=True, exist_ok=True)

        # 1. Render each video clip to a temp file (trim), then concat if >1.
        rendered = []
        for i, c in enumerate(self.video_clips):
            out = work / f"clip_{i}_{c.id}.mp4"
            ffmpeg_utils.trim(c.source_path, c.in_point, c.out_point, str(out), mode=mode)
            rendered.append(str(out))

        if len(rendered) == 1:
            video_stage = rendered[0]
        else:
            video_stage = str(work / "concat.mp4")
            ffmpeg_utils.concat(rendered, video_stage, reencode=(mode == "precise"))

        # 2. Mix in audio clips (pure remux, does not touch video quality).
        if self.audio_clips:
            overlays = [
                ffmpeg_utils.AudioOverlay(
                    path=c.source_path,
                    start=c.timeline_start,
                    volume=c.volume,
                    trim_start=c.in_point,
                    trim_end=c.out_point,
                )
                for c in self.audio_clips
            ]
            ffmpeg_utils.mux_audio_tracks(
                video_stage, overlays, output_path, keep_original_audio=self.keep_original_audio
            )
        else:
            import shutil as _shutil
            _shutil.copy(video_stage, output_path)

        return output_path

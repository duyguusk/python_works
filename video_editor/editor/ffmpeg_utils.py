"""Thin wrapper around ffmpeg/ffprobe for video/audio processing.

Design goals:
 - Never re-encode the video stream unless the operation truly requires it
   (adding/mixing audio is a pure remux -> zero quality loss).
 - When the video stream must be cut, offer both a fast "copy" mode
   (bit-exact, snaps to the nearest keyframe) and a "precise" mode
   (frame-accurate re-encode at a very high/near-lossless quality).
"""
from __future__ import annotations

import json
import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Sequence


class FFmpegError(RuntimeError):
    pass


def _find_binary(name: str) -> str:
    path = shutil.which(name)
    if not path:
        raise FFmpegError(
            f"'{name}' bulunamadi. Lutfen ffmpeg kurun (apt install ffmpeg)."
        )
    return path


def _run(cmd: Sequence[str]) -> subprocess.CompletedProcess:
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if proc.returncode != 0:
        raise FFmpegError(
            f"Komut basarisiz oldu ({proc.returncode}): {' '.join(cmd)}\n{proc.stderr}"
        )
    return proc


@dataclass
class MediaInfo:
    path: str
    duration: float
    width: int
    height: int
    fps: float
    has_video: bool
    has_audio: bool
    video_codec: str | None
    audio_codec: str | None
    sample_rate: int | None


def probe(path: str) -> MediaInfo:
    ffprobe = _find_binary("ffprobe")
    cmd = [
        ffprobe,
        "-v", "error",
        "-print_format", "json",
        "-show_format",
        "-show_streams",
        str(path),
    ]
    proc = _run(cmd)
    data = json.loads(proc.stdout)

    fmt = data.get("format", {})
    duration = float(fmt.get("duration", 0.0) or 0.0)

    v_stream = next((s for s in data.get("streams", []) if s.get("codec_type") == "video"), None)
    a_stream = next((s for s in data.get("streams", []) if s.get("codec_type") == "audio"), None)

    width = height = 0
    fps = 0.0
    video_codec = None
    if v_stream:
        width = int(v_stream.get("width", 0) or 0)
        height = int(v_stream.get("height", 0) or 0)
        video_codec = v_stream.get("codec_name")
        rate = v_stream.get("avg_frame_rate") or v_stream.get("r_frame_rate") or "0/1"
        num, _, den = rate.partition("/")
        try:
            fps = float(num) / float(den) if den and float(den) != 0 else float(num)
        except (ValueError, ZeroDivisionError):
            fps = 0.0
        if not duration:
            duration = float(v_stream.get("duration", 0.0) or 0.0)

    audio_codec = None
    sample_rate = None
    if a_stream:
        audio_codec = a_stream.get("codec_name")
        sample_rate = int(a_stream.get("sample_rate", 0) or 0) or None
        if not duration:
            duration = float(a_stream.get("duration", 0.0) or 0.0)

    return MediaInfo(
        path=str(path),
        duration=duration,
        width=width,
        height=height,
        fps=fps,
        has_video=v_stream is not None,
        has_audio=a_stream is not None,
        video_codec=video_codec,
        audio_codec=audio_codec,
        sample_rate=sample_rate,
    )


def trim(
    input_path: str,
    start: float,
    end: float,
    output_path: str,
    mode: str = "precise",
) -> str:
    """Cut [start, end) seconds out of input_path into output_path.

    mode="copy": stream copy, instant, bit-exact, but the actual cut point
        snaps to the nearest preceding keyframe (typical for fast editors).
    mode="precise": frame-accurate re-encode at a visually lossless quality
        (CRF 16, keeps original resolution/fps) so the quality loss is
        imperceptible while the cut point is exact.
    """
    ffmpeg = _find_binary("ffmpeg")
    duration = max(0.0, end - start)
    if mode == "copy":
        cmd = [
            ffmpeg, "-y",
            "-ss", f"{start:.6f}",
            "-i", str(input_path),
            "-t", f"{duration:.6f}",
            "-c", "copy",
            "-avoid_negative_ts", "make_zero",
            str(output_path),
        ]
    elif mode == "precise":
        cmd = [
            ffmpeg, "-y",
            "-ss", f"{start:.6f}",
            "-i", str(input_path),
            "-t", f"{duration:.6f}",
            "-c:v", "libx264", "-crf", "16", "-preset", "slow",
            "-c:a", "aac", "-b:a", "320k",
            str(output_path),
        ]
    else:
        raise ValueError("mode must be 'copy' or 'precise'")
    _run(cmd)
    return str(output_path)


def concat(clip_paths: Sequence[str], output_path: str, reencode: bool = False) -> str:
    """Concatenate clips (already same codec/resolution) end to end."""
    ffmpeg = _find_binary("ffmpeg")
    list_file = Path(output_path).with_suffix(".concat.txt")
    with open(list_file, "w") as fh:
        for p in clip_paths:
            fh.write(f"file '{Path(p).resolve()}'\n")
    try:
        if reencode:
            cmd = [
                ffmpeg, "-y", "-f", "concat", "-safe", "0",
                "-i", str(list_file),
                "-c:v", "libx264", "-crf", "16", "-preset", "slow",
                "-c:a", "aac", "-b:a", "320k",
                str(output_path),
            ]
        else:
            cmd = [
                ffmpeg, "-y", "-f", "concat", "-safe", "0",
                "-i", str(list_file),
                "-c", "copy",
                str(output_path),
            ]
        _run(cmd)
    finally:
        list_file.unlink(missing_ok=True)
    return str(output_path)


@dataclass
class AudioOverlay:
    path: str
    start: float  # seconds, position on the timeline where this audio starts
    volume: float = 1.0
    trim_start: float = 0.0  # seconds to trim off the start of the source audio
    trim_end: float | None = None  # seconds; None = until end of source


def mux_audio_tracks(
    video_path: str,
    overlays: Sequence[AudioOverlay],
    output_path: str,
    keep_original_audio: bool = True,
) -> str:
    """Mix one or more extra audio tracks onto a video, without touching the
    video stream at all (pure remux -> zero video quality loss).
    """
    ffmpeg = _find_binary("ffmpeg")
    info = probe(video_path)

    cmd = [ffmpeg, "-y", "-i", str(video_path)]
    for ov in overlays:
        cmd += ["-i", str(ov.path)]

    filter_parts = []
    mix_inputs = []

    if keep_original_audio and info.has_audio:
        filter_parts.append("[0:a]anull[base_a]")
        mix_inputs.append("[base_a]")

    for idx, ov in enumerate(overlays, start=1):
        label_trim = f"[t{idx}]"
        trim_filter = f"[{idx}:a]atrim=start={ov.trim_start}"
        if ov.trim_end is not None:
            trim_filter += f":end={ov.trim_end}"
        trim_filter += f",asetpts=PTS-STARTPTS{label_trim}"
        filter_parts.append(trim_filter)

        delay_ms = max(0, int(round(ov.start * 1000)))
        label_out = f"[a{idx}]"
        filter_parts.append(
            f"{label_trim}adelay={delay_ms}|{delay_ms},volume={ov.volume}{label_out}"
        )
        mix_inputs.append(label_out)

    if not mix_inputs:
        raise ValueError("No audio to mux (no overlays and no original audio kept)")

    if len(mix_inputs) == 1:
        filter_parts.append(f"{mix_inputs[0]}anull[mixout]")
    else:
        filter_parts.append(
            "".join(mix_inputs)
            + f"amix=inputs={len(mix_inputs)}:duration=longest:dropout_transition=0[mixout]"
        )

    filter_complex = ";".join(filter_parts)

    cmd += [
        "-filter_complex", filter_complex,
        "-map", "0:v",
        "-map", "[mixout]",
        "-c:v", "copy",
        "-c:a", "aac", "-b:a", "320k",
        "-fflags", "+genpts",
        str(output_path),
    ]
    _run(cmd)
    return str(output_path)


def extract_audio(input_path: str, output_path: str) -> str:
    ffmpeg = _find_binary("ffmpeg")
    cmd = [ffmpeg, "-y", "-i", str(input_path), "-vn", "-c:a", "pcm_s16le", str(output_path)]
    _run(cmd)
    return str(output_path)


def generate_waveform_peaks(input_path: str, num_peaks: int = 800) -> list[float]:
    """Return `num_peaks` normalized (0..1) amplitude peaks for a quick
    timeline waveform preview, using ffmpeg to decode to raw PCM.
    """
    import numpy as np

    ffmpeg = _find_binary("ffmpeg")
    cmd = [
        ffmpeg, "-y", "-i", str(input_path),
        "-vn", "-ac", "1", "-ar", "22050",
        "-f", "s16le", "-",
    ]
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if proc.returncode != 0 or not proc.stdout:
        return [0.0] * num_peaks
    samples = np.frombuffer(proc.stdout, dtype=np.int16).astype(np.float32) / 32768.0
    if samples.size == 0:
        return [0.0] * num_peaks
    chunk = max(1, samples.size // num_peaks)
    peaks = []
    for i in range(num_peaks):
        seg = samples[i * chunk: (i + 1) * chunk]
        peaks.append(float(np.abs(seg).max()) if seg.size else 0.0)
    return peaks

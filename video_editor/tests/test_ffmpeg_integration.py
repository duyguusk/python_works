import shutil
import subprocess

import pytest

from editor import ffmpeg_utils
from editor.project import Project

pytestmark = pytest.mark.skipif(not shutil.which("ffmpeg"), reason="ffmpeg not installed")


@pytest.fixture(scope="module")
def sample_video(tmp_path_factory):
    """A synthetic 6s, 25fps, 320x240 video with a sine-wave audio track."""
    out = tmp_path_factory.mktemp("media") / "sample.mp4"
    cmd = [
        "ffmpeg", "-y",
        "-f", "lavfi", "-i", "testsrc=duration=6:size=320x240:rate=25",
        "-f", "lavfi", "-i", "sine=frequency=440:duration=6",
        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac",
        str(out),
    ]
    subprocess.run(cmd, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return str(out)


@pytest.fixture(scope="module")
def sample_audio(tmp_path_factory):
    """A synthetic 3s mono voiceover-like audio file."""
    out = tmp_path_factory.mktemp("media") / "voice.wav"
    cmd = ["ffmpeg", "-y", "-f", "lavfi", "-i", "sine=frequency=880:duration=3", str(out)]
    subprocess.run(cmd, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return str(out)


def test_probe(sample_video):
    info = ffmpeg_utils.probe(sample_video)
    assert info.has_video and info.has_audio
    assert info.width == 320 and info.height == 240
    assert 5.5 < info.duration < 6.5


def test_trim_copy_mode(sample_video, tmp_path):
    out = tmp_path / "trimmed_copy.mp4"
    ffmpeg_utils.trim(sample_video, 1.0, 4.0, str(out), mode="copy")
    info = ffmpeg_utils.probe(str(out))
    assert info.duration > 0
    assert info.has_video


def test_trim_precise_mode_is_frame_accurate(sample_video, tmp_path):
    out = tmp_path / "trimmed_precise.mp4"
    ffmpeg_utils.trim(sample_video, 1.0, 4.0, str(out), mode="precise")
    info = ffmpeg_utils.probe(str(out))
    assert 2.8 < info.duration < 3.2
    assert info.width == 320 and info.height == 240


def test_concat_two_clips(sample_video, tmp_path):
    clip_a = tmp_path / "a.mp4"
    clip_b = tmp_path / "b.mp4"
    ffmpeg_utils.trim(sample_video, 0.0, 2.0, str(clip_a), mode="precise")
    ffmpeg_utils.trim(sample_video, 2.0, 5.0, str(clip_b), mode="precise")

    out = tmp_path / "joined.mp4"
    ffmpeg_utils.concat([str(clip_a), str(clip_b)], str(out), reencode=True)
    info = ffmpeg_utils.probe(str(out))
    assert 4.5 < info.duration < 5.5


def test_mux_audio_keeps_video_stream_untouched(sample_video, sample_audio, tmp_path):
    out = tmp_path / "with_voiceover.mp4"
    overlays = [ffmpeg_utils.AudioOverlay(path=sample_audio, start=1.0, volume=1.0)]
    ffmpeg_utils.mux_audio_tracks(sample_video, overlays, str(out), keep_original_audio=True)

    info_in = ffmpeg_utils.probe(sample_video)
    info_out = ffmpeg_utils.probe(str(out))
    assert info_out.video_codec == info_in.video_codec
    assert info_out.width == info_in.width and info_out.height == info_in.height
    assert info_out.has_audio


def test_waveform_peaks_shape(sample_audio):
    peaks = ffmpeg_utils.generate_waveform_peaks(sample_audio, num_peaks=100)
    assert len(peaks) == 100
    assert any(p > 0 for p in peaks)


def test_full_project_export_with_split_and_voiceover(sample_video, sample_audio, tmp_path):
    proj = Project()
    proj.load_source(sample_video)

    clip_id = proj.video_clips[0].id
    proj.split_clip(clip_id, 3.0)
    assert len(proj.video_clips) == 2

    proj.add_audio_clip(sample_audio, timeline_start=0.5, volume=0.7, name="voiceover")

    out = tmp_path / "export.mp4"
    proj.export(str(out), mode="precise", work_dir=str(tmp_path / "work"))

    info = ffmpeg_utils.probe(str(out))
    assert info.has_video and info.has_audio
    assert 5.0 < info.duration < 6.5

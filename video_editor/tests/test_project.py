import json

import pytest

from editor.project import Project, VideoClip, AudioClip


def make_project_with_clip(duration=10.0, source="fake.mp4"):
    proj = Project()
    proj.source_path = source
    proj.video_clips = [VideoClip(source_path=source, in_point=0.0, out_point=duration)]
    return proj


def test_timeline_duration_single_clip():
    proj = make_project_with_clip(10.0)
    assert proj.timeline_duration() == 10.0


def test_split_clip_creates_two_clips():
    proj = make_project_with_clip(10.0)
    clip_id = proj.video_clips[0].id
    proj.split_clip(clip_id, 4.0)
    assert len(proj.video_clips) == 2
    assert proj.video_clips[0].in_point == 0.0
    assert proj.video_clips[0].out_point == 4.0
    assert proj.video_clips[1].in_point == 4.0
    assert proj.video_clips[1].out_point == 10.0
    assert proj.timeline_duration() == 10.0


def test_split_clip_out_of_range_raises():
    proj = make_project_with_clip(10.0)
    clip_id = proj.video_clips[0].id
    with pytest.raises(ValueError):
        proj.split_clip(clip_id, 0.0)
    with pytest.raises(ValueError):
        proj.split_clip(clip_id, 10.0)


def test_trim_clip_updates_in_out():
    proj = make_project_with_clip(10.0)
    clip_id = proj.video_clips[0].id
    proj.trim_clip(clip_id, new_in=1.0, new_out=8.0)
    assert proj.video_clips[0].in_point == 1.0
    assert proj.video_clips[0].out_point == 8.0
    assert proj.timeline_duration() == 7.0


def test_trim_clip_invalid_range_raises():
    proj = make_project_with_clip(10.0)
    clip_id = proj.video_clips[0].id
    with pytest.raises(ValueError):
        proj.trim_clip(clip_id, new_in=9.0, new_out=2.0)


def test_delete_clip():
    proj = make_project_with_clip(10.0)
    clip_id = proj.video_clips[0].id
    proj.split_clip(clip_id, 4.0)
    first_id = proj.video_clips[0].id
    proj.delete_clip(first_id)
    assert len(proj.video_clips) == 1
    assert proj.timeline_duration() == 6.0


def test_delete_missing_clip_raises():
    proj = make_project_with_clip(10.0)
    with pytest.raises(KeyError):
        proj.delete_clip("doesnotexist")


def test_reorder_clips():
    proj = make_project_with_clip(10.0)
    clip_id = proj.video_clips[0].id
    proj.split_clip(clip_id, 4.0)
    ids = [c.id for c in proj.video_clips]
    proj.reorder_clips(list(reversed(ids)))
    assert [c.id for c in proj.video_clips] == list(reversed(ids))


def test_reorder_rejects_mismatched_ids():
    proj = make_project_with_clip(10.0)
    with pytest.raises(ValueError):
        proj.reorder_clips(["bogus"])


def test_audio_clip_lifecycle():
    proj = make_project_with_clip(10.0)
    clip = AudioClip(source_path="voice.wav", timeline_start=2.0, in_point=0.0, out_point=3.0)
    proj.audio_clips.append(clip)
    proj.move_audio_clip(clip.id, 5.0)
    assert proj.audio_clips[0].timeline_start == 5.0
    proj.set_audio_volume(clip.id, 0.5)
    assert proj.audio_clips[0].volume == 0.5
    proj.remove_audio_clip(clip.id)
    assert proj.audio_clips == []


def test_remove_missing_audio_clip_raises():
    proj = make_project_with_clip(10.0)
    with pytest.raises(KeyError):
        proj.remove_audio_clip("nope")


def test_serialization_roundtrip(tmp_path):
    proj = make_project_with_clip(10.0)
    proj.audio_clips.append(
        AudioClip(source_path="voice.wav", timeline_start=1.5, in_point=0.0, out_point=3.0, volume=0.8, name="voice")
    )
    path = tmp_path / "project.json"
    proj.save(str(path))

    raw = json.loads(path.read_text())
    assert raw["source_path"] == "fake.mp4"

    loaded = Project.load(str(path))
    assert loaded.source_path == proj.source_path
    assert len(loaded.video_clips) == 1
    assert loaded.video_clips[0].out_point == 10.0
    assert len(loaded.audio_clips) == 1
    assert loaded.audio_clips[0].name == "voice"
    assert loaded.audio_clips[0].volume == 0.8

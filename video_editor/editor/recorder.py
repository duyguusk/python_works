"""Microphone recording, meant to run while the video preview plays back
so the user can record a voiceover directly over the video.
"""
from __future__ import annotations

import queue
import threading
import time
from pathlib import Path

import numpy as np
import sounddevice as sd
import soundfile as sf


class AudioRecorder:
    """Records microphone input to a WAV file.

    Usage:
        rec = AudioRecorder(output_path)
        rec.start()          # call when video playback starts
        ...
        rec.stop()           # call when playback is paused/stopped
        rec.elapsed_seconds   # how much audio has actually been captured
    """

    def __init__(self, output_path: str, samplerate: int = 44100, channels: int = 1, device: int | None = None):
        self.output_path = str(output_path)
        self.samplerate = samplerate
        self.channels = channels
        self.device = device

        self._queue: "queue.Queue[np.ndarray]" = queue.Queue()
        self._stream: sd.InputStream | None = None
        self._writer_thread: threading.Thread | None = None
        self._file: sf.SoundFile | None = None
        self._frames_written = 0
        self._stop_event = threading.Event()
        self._lock = threading.Lock()
        self._recording = False

    @property
    def is_recording(self) -> bool:
        return self._recording

    @property
    def elapsed_seconds(self) -> float:
        with self._lock:
            return self._frames_written / float(self.samplerate)

    def _callback(self, indata, frames, time_info, status):
        self._queue.put(indata.copy())

    def _writer_loop(self):
        while not self._stop_event.is_set() or not self._queue.empty():
            try:
                data = self._queue.get(timeout=0.1)
            except queue.Empty:
                continue
            self._file.write(data)
            with self._lock:
                self._frames_written += len(data)

    def start(self) -> None:
        if self._recording:
            return
        Path(self.output_path).parent.mkdir(parents=True, exist_ok=True)
        self._file = sf.SoundFile(
            self.output_path, mode="w", samplerate=self.samplerate,
            channels=self.channels, subtype="PCM_16",
        )
        self._frames_written = 0
        self._stop_event.clear()
        self._writer_thread = threading.Thread(target=self._writer_loop, daemon=True)
        self._writer_thread.start()
        self._stream = sd.InputStream(
            samplerate=self.samplerate, channels=self.channels,
            device=self.device, callback=self._callback,
        )
        self._stream.start()
        self._recording = True

    def stop(self) -> str:
        if not self._recording:
            return self.output_path
        self._recording = False
        self._stream.stop()
        self._stream.close()
        self._stop_event.set()
        self._writer_thread.join(timeout=5)
        self._file.close()
        return self.output_path

    @staticmethod
    def list_input_devices() -> list[dict]:
        devices = sd.query_devices()
        return [
            {"index": i, "name": d["name"], "channels": d["max_input_channels"]}
            for i, d in enumerate(devices)
            if d["max_input_channels"] > 0
        ]

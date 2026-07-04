# Video Editor

CapCut benzeri, basit ama işlevsel bir masaüstü video düzenleyici: video kes/böl,
ses dosyası ekle, uygulama içinden mikrofonla video üzerine ses kaydet (voiceover),
ve videoyu kalite kaybı olmadan dışa aktar.

## Kurulum

Sistem bağımlılığı olarak `ffmpeg` gerekir:

```bash
sudo apt-get install ffmpeg libportaudio2
```

Python bağımlılıkları:

```bash
pip install -r requirements.txt
```

## Çalıştırma

```bash
python main.py
```

## Özellikler

- **Video Aç**: Bir video dosyası yükler, önizleme oynatıcıda gösterir.
- **Timeline**: Video parçalarını (klip) ve ses parçalarını (orijinal ses, eklenen
  ses dosyaları, mikrofon kayıtları) gösteren bir zaman çizelgesi.
  - Video klibinin sol/sağ kenarından sürükleyerek **kırpma (trim)**.
  - **Böl (Split)**: Oynatma başlığındaki (playhead) noktadan seçili klibi ikiye böler.
  - **Sil (Delete)**: Seçili video veya ses klibini kaldırır.
  - Ses kliplerini sürükleyerek zaman çizelgesinde **taşıma**, kenarlarından **kırpma**.
- **Ses Dosyası Ekle**: Bir müzik/ses dosyasını playhead konumunda timeline'a ekler.
- **Ses Kaydet (Voiceover)**: Video oynatılırken mikrofonunuzdan doğrudan kayıt alır;
  kayıt bittiğinde otomatik olarak playhead konumunda yeni bir ses klibi olarak eklenir.
- **Export**: İki kalite modu sunar:
  - **Precise** (varsayılan, önerilen): Kesim noktaları tam (frame-accurate),
    çok yüksek kalite (CRF 16, görsel olarak kayıpsız).
  - **Copy**: En hızlı, bit-eksakt kopya; kesim en yakın keyframe'e yapışır.
  - Ses ekleme/karıştırma işlemi (voiceover, müzik) video akışına hiç dokunmadan
    (remux) yapılır, yani **video kalitesi asla bozulmaz**.
- **Proje Kaydet/Aç**: Timeline durumunu JSON olarak kaydeder, sonra kaldığınız
  yerden devam edebilirsiniz.

## Mimari

```
video_editor/
  editor/
    ffmpeg_utils.py   # ffmpeg/ffprobe sarmalayıcı: probe, trim, concat, mux, waveform
    project.py        # Timeline veri modeli: VideoClip/AudioClip, export()
    recorder.py        # sounddevice + soundfile ile mikrofon kaydı
  ui/
    main_window.py     # PySide6 ana pencere: önizleme, transport, export
    timeline_widget.py  # El yapımı (QWidget paint) timeline: trim/split/drag
  tests/
    test_project.py             # Timeline veri modeli birim testleri
    test_ffmpeg_integration.py  # Gerçek ffmpeg ile uçtan uca testler
```

## Testler

```bash
pytest video_editor/tests -v
```

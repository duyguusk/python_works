# Video Editor — iOS (Native, Swift)

Masaüstü uygulamayla aynı fikri iPhone için native olarak (SwiftUI + AVFoundation)
uygulayan versiyon: video kes/böl, ses dosyası ekle, uygulama içinden mikrofonla
video üzerine ses kaydet (voiceover), kalite kaybı olmadan dışa aktar.

> **Bu ortamda derlenip çalıştırılmadı.** Bu sandbox Linux'tur; iOS/SwiftUI/
> AVFoundation derlemek ve simülatörde çalıştırmak için Xcode + macOS gerekir,
> bu ortamda ikisi de yok. Kod dikkatlice, bilinen doğru AVFoundation/SwiftUI
> API'leriyle yazıldı ve modeldeki mantık (`Project.swift`) masaüstü Python
> sürümüyle satır satır aynı (aynı testler Swift'e çevrildi), ama gerçek bir
> Xcode derlemesinden geçmedi. Xcode'da ilk açtığınızda küçük derleme
> hatalarıyla karşılaşırsanız (örn. bir API imzası farkı) şaşırmayın —
> mimari ve mantık doğru, olası düzeltmeler kozmetik olacaktır.

## Kurulum

1. [XcodeGen](https://github.com/yonaskolb/XcodeGen) kurun (Mac'te):
   ```bash
   brew install xcodegen
   ```
2. Bu klasörde proje dosyasını üretin:
   ```bash
   cd ios_video_editor
   xcodegen generate
   ```
3. `VideoEditorMobile.xcodeproj` dosyasını Xcode'da açın, bir iPhone
   simülatörü veya gerçek cihaz seçip çalıştırın (⌘R).

Gerçek cihazda mikrofon ve galeri izinleri için `project.yml` içindeki
`Info.plist` açıklamaları zaten tanımlı (mikrofon, kamera, galeri okuma/yazma).

## Özellikler

- **Video Seç**: `PhotosPicker` ile galeriden video seçilir, uygulamanın kendi
  sandbox'ına kopyalanır.
- **Timeline**: Video kliplerini ve ses kliplerini gösteren, elle çizilmiş
  (Canvas tabanlı) bir zaman çizelgesi.
  - Video klibinin kenarından sürükleyerek **kırpma (trim)**.
  - **Böl**: playhead konumunda seçili klibi ikiye böler.
  - **Sil**: seçili video/ses klibini kaldırır.
  - Ses kliplerini sürükleyerek **taşıma**, kenarlarından **kırpma**.
- **Ses Ekle**: Dosyalar uygulamasından bir ses/müzik dosyası içe aktarır.
- **Ses Kaydet**: Video oynatılırken mikrofondan kayıt alır (echo cancellation
  için `.voiceChat` modu kullanılır — en iyi sonuç için kulaklık önerilir),
  kayıt bitince playhead konumunda otomatik ses klibi olarak eklenir.
- **Export**: İki kalite modu:
  - **Precise** (önerilen): `AVAssetExportPresetHighestQuality` ile
    kare-doğru (frame-accurate), görsel olarak kayıpsız kesim.
  - **Copy**: `AVAssetExportPresetPassthrough` ile bit-eksakt, en hızlı;
    kesim en yakın keyframe'e yapışır.
  - Ses karıştırma iki aşamalıdır: önce tüm ses kaynakları tek bir AAC
    parçasına karıştırılır (yalnızca ses, video'ya dokunulmaz), sonra bu
    karışık ses ile **orijinal video akışı** `AVAssetReader`/`AVAssetWriter`
    ile sample'lar kopyalanarak (passthrough, `outputSettings: nil`)
    yeniden birleştirilir — yani **video hiçbir zaman yeniden encode edilmez**.
- Dışa aktarılan video, sistem paylaşım sayfası (share sheet) üzerinden
  galeriye kaydedilebilir veya paylaşılabilir.

## Mimari

```
ios_video_editor/
  project.yml                          # XcodeGen proje tanımı
  VideoEditorMobile/
    App/VideoEditorMobileApp.swift      # @main giriş noktası
    Models/
      Project.swift                     # Timeline veri modeli (Python project.py ile birebir aynı mantık)
      Movie.swift                       # PhotosPicker'dan gelen videoyu sandbox'a kopyalayan Transferable
    Engine/
      MediaEngine.swift                 # AVFoundation: probe/trim/concat/muxAudio/waveform/export
      AudioRecorder.swift                # AVAudioRecorder ile mikrofon kaydı
    Views/
      ContentView.swift                 # Ana ekran: önizleme, transport, edit toolbar, export
      PlayerViewModel.swift             # AVPlayer sarmalayıcı: klip sınırlarını atlayarak timeline önizlemesi
      TimelineView.swift                 # Canvas tabanlı, sürüklenebilir timeline
      ExportOptionsView.swift            # Kalite modu seçim sheet'i
      ShareSheet.swift                   # UIActivityViewController sarmalayıcı
  VideoEditorMobileTests/
    ProjectModelTests.swift              # Timeline modeli için XCTest (AVFoundation'a bağımlı değil)
```

## Testler

```bash
xcodebuild test -project VideoEditorMobile.xcodeproj -scheme VideoEditorMobile \
  -destination 'platform=iOS Simulator,name=iPhone 15'
```

`ProjectModelTests` tamamen `Foundation` üzerine kurulu (AVFoundation'a bağımlı
değil), bu yüzden masaüstü Python testleriyle (`test_project.py`) birebir
aynı senaryoları kapsar: split/trim/delete/reorder, ses klibi ekleme/taşıma/
silme, JSON kaydet-yükle.

# Fuad Player — Devir Notu (Handoff)

Tarih: 19 Aralık 2026 · Son sürüm: **2.45** · Dil: kullanıcıyla her zaman **Türkçe** konuş.

## 1. Proje nedir
- Infuse kalitesinde, ücretsiz iOS video oynatıcı. KSPlayer 2.3.4 (FFmpeg) üzerine SwiftUI.
- Repo: `github.com/Futik0007/fuad-player` (public). Kaynaklar `Sources/` altında (~5.500 satır Swift).
- Bundle: `com.futik0007.fuadplayer`, iOS 16+. Sürüm `project.yml` içinde `MARKETING_VERSION`.
- Kullanıcının hedefi: "en babası" oynatıcı. Şartları: uygulama geçişlerinde hiçbir şey değişmesin (siyah ekran, donma, çift görüntü yok), basılı tutunca 2x akıcı (takılma yok), her özellikte güç tasarrufu.

## 2. Derleme ve kurulum
- `main`'e her push → GitHub Actions (`.github/workflows/build.yml`, `macos-26`, Xcode 26, XcodeGen) → imzasız `FuadPlayer.ipa`.
- Ipa ve `version.json`, "latest" etiketli release'e yüklenir. Build numarası = `github.run_number`.
- Telefona AltStore ile kurulur. Mac'te AltServer menü çubuğunda açık olmalı.
- Uygulamadaki **Güncelle** düğmesi `altstore://install?url=...` açar (Updater.swift, version.json'a bakar).
- Ücretsiz Apple ID sınırları: aynı anda 3 uygulama (şu an AltStore + Fuad Player), haftada 10 App ID (3 kullanıldı). Güncellemeler yeni App ID harcamaz. İmza 7 günde bir yenilenir.
- Akış: değişiklik → sürümü artır → push → CI'ı bekle (~6–8 dk) → kullanıcıya "Güncelle'ye bas" de.

## 3. Dosya haritası
| Dosya | İçerik |
|---|---|
| PlayerModel.swift | Oynatıcının çekirdeği: zaman/ticker, seek, 2x basılı tutma, zoom, ses yükseltme, gece modu, altyazı/ses seçimi ve hafızası, bölümler, sonraki bölüm, uyku, tekrar, A-B, kilit ekranı, AirPlay, ekran yansıtma, `SmoothOptions` (kare zamanlaması) |
| PlayerScreen.swift | Oynatıcı ekranı, jestler, Infuse benzeri kontroller, hacim göstergesi, AirPlay hapı |
| PlayerMenus.swift | Hızlı menü (5 satır: Volume Boost, Speed, Audio, Subtitles, Advanced) ve Advanced Options (Video / Audio / Subtitles / More) |
| Remuxer.swift | AirPlay için MKV→MP4 kopya (video+ses kopyalanır, yazı altyazılar mov_text'e çevrilir) |
| ExternalDisplay.swift | Ekran yansıtma sahnesi (TV'de tam ekran video + altyazı) |
| SubtitleFiles.swift | UTF-8 olmayan .srt'leri (Türkçe cp1254 vb.) UTF-8'e çevirir |
| MediaName.swift | Dosya adından dizi/film adı ve "S2 • E5" çıkarır; cam (glass) stilleri |
| Library / LibraryView / FilesView / DetailView | Kütüphane, Ana sayfa rafları, dosyalar, arama, detay |
| SettingsView / AppSettings | Ayarlar (UserDefaults) |
| Thumbnails / PhotosImport / Updater / Orientation | Küçük resimler, Fotoğraflar'dan içe aktarma, güncelleme, yön kilidi + AppDelegate |
| Metadata.swift | Çevrimiçi dizi/film bilgisi (TVmaze, iTunes), `displayTitle` vb. |
| MacRemote.swift | Mac Remote istemcisi (Bonjour + TCP), Mac ses/parlaklık |
| AirPlayServer.swift | AirPlay kopyasını Wi-Fi'da HTTP ile sunan mini sunucu |
| SubtitleTranslation.swift | Altyazı çıkarma (FFmpeg) + Apple Translation ile çeviri |
| HLS.swift | AirPlay için istek üzerine HLS (MPEG-TS segment, WebVTT, ADTS) |

## 4. Önemli teknik tuzaklar (KSPlayer)
- `KSVideoPlayer`'a **`.id(...)` koyma**: görünüm yeniden yaratılınca eski coordinator yeni oynatıcıyı sıfırlıyor ve video donuyor (2.15'te düzeltildi). Motor değişimi `playerLayer.set(url:options:)` ile yerinde yapılıyor (`switchEngine`).
- KSPlayerLayer, AirPlay aktifken yeni URL'leri zorla AVPlayer'a yönlendiriyor; AVPlayer MKV açamaz. Bu yüzden `MPVolumeViewWirelessRouteActiveDidChange` gözlemcisi kaldırılıyor.
- `KSPlayerLayer` bir UIView değil (NSObject). Video katmanları `MetalPlayView`'in alt görünümleri; yansıtmada bunlar taşınıyor.
- Duraklatıp uygulamadan çıkıp dönünce: `redrawPausedFrame()` son kareyi yeniden basar (eski "donmuş kare overlay" çift görüntü yapıyordu).
- 2x akıcılığı: `SmoothOptions.videoClockSync` + `fastMode` eşiği.
- Otomatik AirPlay bağlanmasın diye ses oturumu politikası `.default`.

## 5. AirPlay / Yansıtma durumu (TV ile henüz TEST EDİLMEDİ)
- MP4/MOV: AirPlay'de doğrudan AVPlayer'a geçer, görüntü+ses gider.
- MKV: AirPlay'e bağlanınca otomatik olarak `Caches/AirPlay/<id>.airplay.mp4` kopyası yapılır (ilerleme hapı + iptal), sonra AVPlayer'a geçilir. Yazı altyazılar kopyaya eklenir ve hafızadaki dil seçilir (`selectCopySubtitle`). PGS (resim altyazı) taşınamaz. Kopya kapatınca silinir.
- Ekran Yansıtma: 2.16'da Info.plist'e `UIApplicationSceneManifest` / `UIWindowSceneSessionRoleExternalDisplayNonInteractive` eklendi → `ExternalSceneDelegate`. Önceden bu eksikti ve yansıtmada sadece ses gidiyordu.
- **İlk yapılacak:** kullanıcıyla TV'de dene: (1) MKV + AirPlay görüntü ve altyazı geliyor mu, (2) Ekran Yansıtma'da video TV'de tam ekran mı, altyazı var mı, (3) 2.16 sonrası uygulama normal açılıyor mu (sahne manifesti ana pencereyi bozmamalı).

## 6. Bekleyen / fikirler
- Uygulama geçişi akıcılığı ve 2x FPS'i Mac + iPhone Mirroring ile tekrar doğrula (Oynatma Bilgisi → More sekmesinde).
- Kullanıcı: "Önemli olan player kısmı, uygulamanın gerisi zamanla gelişir." Öncelik oynatıcı.
- Infuse'daki gibi bölüm adı (ör. "The Ghost of Harrenhal") için metadata (TMDB) ileride eklenebilir.

## 6b. 2.18'de yapılanlar (19 Aralık) — kullanıcı henüz TEST ETMEDİ
18 Aralık'ta bildirilen 4 eksik kodda düzeltildi, CI başarılı:
1. **Ayarlar panosu (QuickMenu):** Infuse tarzı. 5 büyük satır (ikon + başlık + sağda değer + ›), kaydırmasız. Satıra dokununca seçenekler aynı pano içinde açılıyor (‹ geri), seçim yapınca ana satırlara dönüyor. Konum: alttaki dişli/AirPlay grubunun tam üstü, sağa hizalı (`ButtonGroupBoundsKey` anchor preference, PlayerScreen.swift). Genişlik yatayda ekranın %32'si (300–380 pt), dikeyde en fazla 360. Satır yüksekliği boş alana göre 40–54 pt. Köşe 30.
2. **AirPlay'de baştan başlama:** KSAVPlayer `startPlayTime`'ı hiç kullanmıyor (KSPlayer 2.3.4 kaynağında doğrulandı). `switchEngine` artık `resumeAt`'i saklıyor, readyToPlay'de `resumeAfterEngineSwitch` seek yapıyor ve oynatma/duraklatma durumunu koruyor. Geçiş sırasında ilerleme 0 olarak kaydedilmiyor.
3. **PiP kendiliğinden açılması:** `KSOptions.canStartPictureInPictureAutomaticallyFromInline = false` (FuadPlayerApp) ve her KSOptions'a açıkça `AppSettings.autoPiP` veriliyor. Ayar varsayılan **kapalı**, yeni anahtar `autoPiP.v2` (eski "açık" değeri taşınmasın diye). Ayarlar'daki "Picture in Picture on Home" ile açılabilir.
4. **Freestyle "cannot play":** Remuxer artık AAC (≤2 kanal) ve AC3'ü kopyalıyor; diğer her şeyi (E-AC3, DTS, TrueHD, FLAC, Opus, 5.1 AAC) `AudioTranscoder` ile 192 kb/s stereo AAC'ye çeviriyor (FFmpegKit'te `aac` encoder var, `ac3` encoder yok). MP4 `movflags=+faststart` ile yazılıyor. Kopya adı `.airplay2.mp4` oldu (eski kopyalar yeniden kullanılmasın diye).
   - Hâlâ şüpheli kalanlar: **HEVC video** (Samsung AirPlay HEVC'yi açamayabilir; telefonda H.264'e çevirmek ağır, `h264_videotoolbox` iOS derlemesinde var mı bilinmiyor) ve **mov_text altyazı**. Freestyle hâlâ hata verirse önce altyazısız, sonra H.264 bir dosyayla dene.
   - MP4/MOV dosyaları kopyasız gidiyor; ses EAC3/FLAC ise Freestyle'da yine düşebilir.

**İlk yapılacak:** kullanıcı Güncelle'ye basıp 2.18'i kursun, sonra: pano görünümü, AirPlay'e geçince kaldığı yerden devam, ana ekrana dönünce PiP açılmaması, Freestyle'da MKV (H.264 ve HEVC ayrı ayrı).

## 6c. 2.19 (19 Aralık) — kullanıcının 2.18 testinden sonra
Kullanıcının 2.18 testinin sonuçları: AirPlay'e geçince kaldığı yerden devam ✔. Mac'e AirPlay: görüntü ✔, altyazı ✔, **ses yok**. Freestyle: hâlâ **"Cannot play"** (bu yazı AVPlayer'ın hatası, `finished(error:)` → errorText). Telefonda **altyazı AirPlay kapalıyken de görünmüyordu**. Altyazı menüsünde 3 "English" aynı anda işaretliydi. Ses menüsünde dil adı olmadan "Track 2" görünüyordu.
- **Altyazı:** KSPlayer `addSubtitle(dataSouce:)` tekrarları elemiyor. Her motor değişiminde gömülü ve dış altyazılar listeye yeniden ekleniyordu; seçili altyazı ölü eski motora ait kalıyordu, bu yüzden hiç çizilmiyordu. Düzeltme: `switchEngine` seçimi `subtitleRestore`'a kaydediyor ve `subtitleModel.url = item.url` ile listeyi boşaltıyor; `selectPreferredSubtitle` önce bunu geri yüklüyor. `subtitleInfos` ayrıca subtitleID'ye göre tekrarları eliyor.
- **AirPlay kopyası altyazıları** (mov_text) artık menüde `CopySubtitle` olarak listeleniyor, seçince TV'de değişiyor (`selectCopySubtitle(_:)`). Telefonda "Playing on <cihaz>" ekranı gösteriliyor (`showsAirPlayScreen`).
- **Mac'te ses yok:** "Track 2" (dil yok) sesin kopyalandığını gösteriyordu, yani büyük ihtimalle AC3. Artık sadece ≤2 kanallı AAC kopyalanıyor; AC3 dahil gerisi stereo AAC'ye çevriliyor. Kopyalanan akışlara metadata (dil) da yazılıyor. Önbellek adı `.airplay3.mp4`.
- **Freestyle:** codec bilgisi hâlâ bilinmiyor. Kullanıcıdan AirPlay kapalıyken Playback Info ekran görüntüsü iste. AC3→AAC değişikliği çözebilir; çözmezse altyazısız yeniden deneme veya HEVC→H.264 (AVAssetExportSession) seçenekleri var.

## 6d. 2.20 (19 Aralık akşam)
Kullanıcı 2.19'u test etti: önceki düzeltmelerin hepsi çalışıyor. Yeni bildirdikleri:
- **Ayarlar panosu taşıyordu** (son satır kesik): satır yüksekliğinin 40 pt alt sınırı vardı, kullanılabilir yükseklik ~200 pt'ydi. Artık `rowHeight = (maxHeight-18)/5` (30–54), pano = 5×satır+18.
- **İsim/açıklama Infuse'dan eksik:** sebep, bizim adı sadece dosya adından çıkarmamız ("GOT.S02E06…" → "GOT"). Infuse çevrimiçi veritabanı kullanıyor. `Metadata.swift` eklendi: diziler TVmaze'den (anahtarsız; `singlesearch?embed=episodes` + `/shows/{id}/images` arka plan), filmler iTunes Search'ten. Sorgu sırası: kısaltma tablosu (GOT→Game of Thrones…), dosya adı, klasör adları. Sonuçlar diskte (`Application Support/metadata.v1.json`), bulunamayanlar 3 gün sonra tekrar deneniyor. Gösterim yerleri: `displayTitle` / `displayDetail` ("S2 • E1 - The North Remembers") / `displayShort` / `episodeLine`; detay sayfasında arka plan görseli, açıklama, tür, puan ve "Information from TVmaze"; AirPlay ekranında bulanık arka plan. Bu ortamdan TVmaze'e erişim kapalı, sadece belgelerden doğrulandı; telefonda test edilmedi.
- **Mac uzaktan kumanda (Infuse'da yok):** `mac-remote/` (Swift, LaunchAgent, Bonjour `_fuadremote._tcp`, CoreAudio ses + DisplayServices parlaklık; ayrı workflow `mac-remote.yml` → `mac-remote` release). Kurulum: `curl -fsSL https://raw.githubusercontent.com/Futik0007/fuad-player/main/mac-remote/install.sh | bash` (şifre gerekmez). Uygulama: `MacRemote.swift`. AirPlay hedefi Mac'in adıyla eşleşince (`remoteMac`) ses tuşları Mac sesini 1/16 adımla değiştiriyor (telefonun AirPlay sesi sabit tutuluyor, `pinnedVolume`), ses çubuğu ve sağ kaydırma Mac sesini, sol kaydırma Mac parlaklığını ayarlıyor. Info.plist'e `NSLocalNetworkUsageDescription` ve `NSBonjourServices` eklendi. Test edilmedi; macOS yerel ağ izni yardımcının duyurusunu engelleyebilir.
- **Hâlâ açık:** Freestyle "Cannot play" (büyük ihtimalle HEVC; Samsung/LG AirPlay HEVC'yi genelde reddediyor, H.264 sorunsuz. Playback Info bekleniyor; çözüm H.264'e çevirmek ya da Ekran Yansıtma). Rusça çalışan ama Dutch/French çalışmayan altyazılar (kaynakları bilinmiyor, liste ekran görüntüsü bekleniyor).
- Console.app'i Claude açmıştı (bu klasöre erişmek için); kullanıcıya bunun macOS'un kendi uygulaması olduğu söylendi.

## 6e. 2.21 ve altyazı çevirileri (19 Aralık 18:10)
- AirPlay kopya modunda (AVPlayer) altyazı menüsünde "Russian/Dutch/French … Translated" görünüyordu. Bunlar dosyada yok: iOS 27'nin cihaz üzerinde İngilizce altyazıdan ürettiği çeviriler (WWDC26 oturum 256). Sadece Apple'ın oynatıcısında (AVPlayer) çıkıyorlar, bizim FFmpeg motorunda çıkmıyorlar. Rusça çalışıyor, Dutch/French çalışmıyor; büyük ihtimalle o dillerin çeviri paketi telefonda yok (doğrulanmadı). Dosyada sadece 1 İngilizce altyazı var.
- 2.21: kopya altyazılarının adları temizlendi ("Russian (Translated)"; `public.machine-generated` özelliği veya adındaki "translated").
- Kullanıcı diğer dillere çeviri istiyor → öneri: Apple Translation framework (iOS 18+, cihaz üzerinde, ücretsiz) ile normal oynatmada da çeviri; dil seçici (Almanca, Türkçe…). Gömülü altyazının tamamını önce FFmpeg ile çıkarıp toplu çevirmek gerekiyor. Kullanıcının onayı bekleniyor.
- Infuse'un bilgileri TMDB'den geliyor (ekranda TMDB logosu, IMDb/RT puanları, oyuncu kadrosu, dizinin yazı logosu). Bizdeki TVmaze/iTunes aynısını veremez; TMDB için ücretsiz API anahtarı gerekiyor (kullanıcı kendisi almalı). Kullanıcının son ekran görüntülerinde başlık hâlâ "GOT" görünüyordu: 2.20 mi yüklüydü, bilgi çekme mi başarısız oldu, belli değil. Kontrol et.
- Kullanıcının dosyası: `On My iPhone › Infuse › Sezon 2 › GOT.S02E01.BDRip.1080p.mkv` (Infuse'un klasörü; bizim kopyamız ayrı).

## 6f. 2.22–2.23 (19 Aralık 18:35)
- 2.22: Playback Info'da Video/Audio codec satırları (eskiden parçalar "seçili" değilse boş kalıyordu), App sürümü ve "Show info" (TVmaze sonucu / bulunamadıysa sebebi ve denenen aramalar) gösteriliyor.
- Kullanıcının GOT S2 dosyası: **H.264 (Baseline diye görünüyor), 8-bit, 1080p, 23.98 fps, ~10 Mbps; ses AC3 5.1 640 kbps.** Yani Freestyle sorunu HEVC değil. TVmaze bilgisi çalışıyor ("Game of Thrones · The Old Gods and the New"); önceki "GOT" ekranları eski sürümdendi.
- 2.23: AirPlay alıcısı kopyayı reddedince (`finished(error:)` veya `.error`, `retryAirPlayIfRefused`) bir kez altyazısız kopyayla (`.airplay3.nosubs.mp4`, `Remuxer.remux(includeSubtitles: false)`) aynı yerden tekrar deneniyor. Bu sırada FFmpeg motoruna dönülüyor, ses TV'de devam ediyor. Alıcının hatası Playback Info'da "AirPlay error" satırında (NSError domain/code, underlying, errorLog). İkinci deneme de başarısız olursa Ekran Yansıtma öneriliyor.
- Altyazısız kopya da reddedilirse sıradaki şüpheliler: H.264 profil/seviye (Baseline 1080p 10 Mbps ilginç), AVPlayer'ın yerel dosyayı Samsung'a sunma biçimi. "AirPlay error" satırına bak.

## 6g. 2.24–2.25 (19 Aralık 19:00)
- 2.23 testi: altyazısız kopya da Freestyle'da reddedildi: `AVFoundationErrorDomain -11870 Cannot play ← NSOSStatusErrorDomain…`. Kullanıcıya göre aynı dosya Infuse'da Freestyle'da sorunsuz oynuyor.
- **2.24: `AirPlayServer.swift`** — kopya artık telefonun Wi-Fi IP'sinde küçük bir HTTP sunucusundan veriliyor (`http://<ip>:<port>/<uuid>.mp4`, GET/HEAD + Range, NWListener). AVPlayer'a dosya yolu yerine bu adres veriliyor, böylece TV videoyu kendisi çekiyor (Infuse da böyle yapıyor). Info.plist'e `NSAppTransportSecurity` (NSAllowsLocalNetworking, NSAllowsArbitraryLoadsForMedia) eklendi, yerel ağ izni metni güncellendi. Kapatınca sunucu duruyor. **Freestyle'da henüz test edilmedi.** Bu da işe yaramazsa sıradaki adım: HLS (fMP4/TS segmentleri) sunmak.
- **2.25 TMDB:** kullanıcı kendi TMDB hesabını açıp v3 API Key aldı. Anahtar **repoya konmadı**; Ayarlar → General → "TMDB API Key" alanına (`AppSettings.tmdbKey`, UserDefaults) kullanıcı yapıştıracak. Anahtar varsa `Metadata.swift` önce TMDB'yi deniyor (search/tv + tv/{id}?append=content_ratings,images,credits + season; search/movie + movie/{id}), olmazsa TVmaze/iTunes. Yeni alanlar: `logoURL`, `contentRating`, `cast`. Detay sayfasında logo, yaş sınırı, "TMDB 82%", oyuncular ve bölüm görselleri; TMDB atıf metni var. Anahtar değişince `sourceChanged()` her şeyi yeniden arıyor.
- **2.25 altyazı çevirisi:** `SubtitleTranslation.swift` — FFmpeg ile seçili (ya da ilk) metin altyazının tamamı çıkarılıyor (`SubtitleExtractor`, diğer akışlar AVDISCARD_ALL), Apple Translation (iOS 18+, `.translationTask` için `TranslationHost` görünümü) ile 150'lik gruplar halinde çevriliyor, `CueSubtitle` olarak ekleniyor. Önbellek: `Caches/Translations/<item>-<track>.<lang>.json`. Menü: Subtitles → "Translate…" → dil listesi (Almanca, Türkçe…). AirPlay kopya modunda kapalı (orada iOS'un kendi çevirileri var). Motor değişince son çeviri geri yükleniyor. Telefonda test edilmedi.

## 6h. 2.26–2.27 (19 Aralık 23:15)
- **Freestyle çalıştı** (2.24/2.25 HTTP sunucusuyla). Kullanıcıya göre Infuse o sırada Freestyle'da çalışmayı bıraktı, bizimki çalıştı. Ama 2.25'te mov_text altyazıları TV'de görünmüyordu.
- **2.26 `HLS.swift`:** AirPlay artık önceden kopya yapmıyor. `HLSSession` (yalnızca H.264): dosyanın indeksinden (MKV Cues, ilk seek'te okunuyor; yoksa video paketleri taranıyor) ~4 sn'lik anahtar kare segmentleri çıkarılıyor. `AirPlayServer`, `/hls/<token>/master.m3u8`, `video.m3u8`, `segN.ts` (istenince FFmpeg ile MPEG-TS, `mpegts_copyts`, zaman damgaları +10 sn kaydırılmış), `subN.m3u8`/`subN.vtt` (tüm altyazı tek WebVTT, `X-TIMESTAMP-MAP=MPEGTS:900000`) sunuyor. Ses: stereo AAC kopyalanıyor, diğerleri `AudioTranscoder(startSample:)` ile 1024-örnek ızgarasına hizalı AAC. Derlemede ADTS muxer yok, bu yüzden `ADTSHeader` başlıkları elle yazıyor ve extradata siliniyor. MP4/MOV dosyaları doğrudan HTTP'den. HEVC, indeks yok ya da alıcı reddetti → `hlsUnsupportedItems` → eski MP4 kopyası (sonra altyazısız kopya). **Henüz test edilmedi:** HLS'nin Samsung'da çalışıp çalışmadığı ve WebVTT altyazının TV'de görünüp görünmediği.
- 2.26 arayüz: hızlı menü Infuse gibi (satır başlığı = mevcut ses/altyazı adı, satıra dokununca liste yerinde açılıyor, panel yukarı büyüyor, genişlik ekranın %29'u). Gelişmiş Seçenekler: düz siyah, tam genişlik satırlar, `ChoiceList` alt sayfaları, altta yüzen kapsül sekme çubuğu (Video/Audio/Subtitles; "More" içerikleri Video'ya taşındı).
- 2.27: Volume Boost satırı geri geldi (Infuse'da da var: "+50%" başlığıyla). AirPlay sırasında ses adı dosyadaki orijinal ad (`audioTitle`, `airPlaySourceAudioName`), "English – AAC" değil. Kopya/HLS altyazıları kendi adlarını koruyor; iOS'un dosyada zaten olan diller için ürettiği çeviriler gizleniyor. S2E2 dosyasında 4 gömülü altyazı var (Russian ×2, English ×2).
- Pil: kullanıcının ekran görüntüsünde Fuad Player %12/29 dk, Infuse %1/3 dk. Dakika başına benzer (0.41 ve ~0.33). Büyük tüketim AirPlay kopyasından geliyordu (4 GB okuma + iki kez yazma); HLS bunu kaldırıyor. KSPlayer'ın display link'i zaten video fps'ine bağlı.

## 6i. 2.28–2.29 (19 Aralık 23:55)
- **2.28 altyazı (AirPlay/Samsung):** HLS'te WebVTT artık video segmentleriyle aynı parçalara bölünüyor (`sub<i>.m3u8` → `sub<i>_<n>.vtt`); tek büyük VTT'yi Samsung okumuyordu. Cue'lar `line:90% position:50% align:center` ile ortalanıyor (Samsung'da sola kayma hatası). Kullanıcı: aynı yöntemle Infuse'da altyazı TV'de görünüyor. **Test sonucu bekleniyor.**
- **2.28 altyazı listesi:** iOS her altyazı için "sadece zorunlu" (forced-only) ikiz ekliyordu ("English 2", "Russian 2"); `selectCopySubtitle()` bunları `.containsOnlyForcedSubtitles` ile atlıyor. Dosyada 2 dil var (Rusça, İngilizce), Infuse da 2 gösteriyor.
- **2.28 Playback Info:** AirPlay satırı yöntemi gösteriyor (HLS stream / file over Wi-Fi / MP4 copy · cihaz adı).
- **2.29 güç:** (1) AirPlay sırasında ekran kilitlenebiliyor (`updateIdleTimer`: yalnızca yerel oynatmada `isIdleTimerDisabled`). Kilitliyken AirPlay'in durmaması lazım; durursa bildirsin. (2) Ekran kilitli/arka planda yalnızca ses dinlerken 15 sn sonra video izi kapatılıyor (`suspendVideo`: track.isEnabled=false + kesin seek, `SmoothOptions.videoSuspended` + `playable` override yalnızca sese bakıyor). Ön plana gelince `resumeVideo` izi açıp kesin seek yapıyor. PiP, AirPlay, harici ekranda devreye girmez.
- **Kalite:** yansıtmada görüntü hiç yeniden kodlanmıyor (HLS ve MP4 kopyada H.264 olduğu gibi kopyalanıyor, MP4 dosyalar doğrudan). Ses: AAC stereo kopyalanıyor; AC3/5.1 → stereo AAC 192 kb/s (çevresel ses stereo olur).
- **Güç için sıradaki fikirler (yapılmadı):** MP4/MOV'u yerelde AVPlayer ile oynatmak (en verimli, ama ses artırma/gece modu FFmpeg filtresine bağlı); KSPlayer'ın AVAudioUnitTimePitch'i hep zincirde; MEPlayerItem 20 Hz zamanlayıcı (KSPlayer içinde, fork gerekir).

## 6j. 2.30 (20 Aralık 00:10)
- Kullanıcı 2.29'da: Samsung'da altyazı **hâlâ yok**; Mac AirPlay'de Rusça↔İngilizce geçişi güncellenmiyor (yalnızca ilk seçim tutuyor).
- **Çözüm denemesi:** HLS master playlist artık yalnızca seçili altyazıyı içeriyor, `DEFAULT=YES` (`master_s<i>.m3u8`; kapalıysa `master.m3u8` altyazısız). Altyazı değişince yeni URL ile yeniden yükleniyor (`selectCopySubtitle(_:)` → `switchEngine`, kaldığı yerden). Uygulamadaki liste `hlsSubtitles`'tan (dosyanın kendi altyazıları). LANGUAGE artık iki harf (rus→ru). VTT cue ayarı yalnızca `align:center`.
- **Idle timer düzeltmesi:** KSPlayerLayer.play() `isIdleTimerDisabled = true` yapıyor; `updateIdleTimer` artık gerçek değere bakıyor (2.29'daki önbellek bunu ezemiyordu).
- **Kilit ekranı düğmeleri:** iOS kilit ekranı ve Denetim Merkezi için aynı düğmeleri gösteriyor, ayrı yapılamaz. Ayar: Settings → "Lock Screen Buttons" (varsayılan: Previous / Next Episode; skip komutları kapatılıyor, sonraki/önceki bölüm varsa). Süre çubuğu sürüklenerek ileri/geri hâlâ yapılabiliyor.
- Samsung yine göstermezse sıradaki seçenek: altyazıyı görüntüye gömmek (H.264 yeniden kodlama → güç/kalite maliyeti) veya Ekran Yansıtma.

## 6k. 2.31 (20 Aralık 00:45)
- Kullanıcı 2.30'da: Samsung'da altyazı yine yok (Infuse aynı dosyada gösteriyor); Samsung'da "preparing" uzun sürüyor (Mac hızlı); Mac'te altyazı dili değişince altyazı kayboluyor, 10 sn geri basınca geliyor; Denetim Merkezi'nde ±10 sn daha önemli.
- **Tespit (büyük olasılık):** VTT parçaları ilk istekte altyazıyı tüm dosyayı okuyarak çıkarıyordu (GB'larca okuma, saniyeler). Samsung altyazıyı bekleyip başlatıyor ve geç gelince bırakıyor; Mac'te yeni dil için de aynı gecikme → kayboluyor, sonra geliyor.
- **2.31:** `SubtitleCache.swift` (yeni): tüm metin altyazılar tek geçişte (`SubtitleExtractor.extractAll`) okunup `Caches/Subtitles/<ad-boyut-zaman>.json`'a yazılıyor. HLS `vtt()` bunu kullanıyor (en çok 6 sn bekler). `startAirPlay` altyazı açıksa URL'yi vermeden önce en çok 12 sn bekliyor. Önceden hazırlık: yerel oynatma başlayınca 8 sn sonra (`prepareForAirPlay`, utility) ve uygulama açılınca Continue Watching'in ilk videosu (`Library.prepareLastPlayed`). `HLSSession.prepared` oturumu önbellekte tutuyor; `releasePieces()` kapanışta. Çeviri de önbelleği kullanıyor.
- Cue ayarı: `position:50% align:center`.
- Playback Info'da "TV asked: master · video · seg · subs a/b" satırı: Samsung altyazı listesini/parçalarını isteyip istemediği görülebilir (subs 0/0 ise TV hiç istemiyor → seçim sorunu; sayılar varsa biçim sorunu).
- Kilit ekranı ayarı varsayılanı **Skip Seconds** (yeni anahtar `lockScreenEpisodes.v2`).

## 6l. 2.32–2.33 (20 Aralık 01:00) — ÖNEMLİ
- Kullanıcının Playback Stats ekranı (Samsung): `AirPlay: MP4 copy`, `AirPlay error: unknown`. Yani Samsung'da **HLS hiç kullanılmıyordu**; her seferinde MP4 kopyaya düşüyordu (uzun "preparing", altyazı yok — mov_text'i Samsung göstermiyor).
- **Sebep:** KSPlayer'ın `KSAVPlayer.updateStatus` readyToPlay'de yerel video izi arıyor; TV'nin oynattığı HLS'te yerel iz yok → `videoTracksUnplayable` → bizim `retryAirPlayIfRefused` HLS'i bıraktı.
- **2.32:** KSPlayer 2.3.4 repoya alındı: `Packages/KSPlayer` (project.yml'de `path:`). Yamalar `Packages/KSPlayer/PATCHES.md`'de: iz yoksa hata değil; `play()` idle timer'a dokunmuyor; 1×'te TimePitch bypass; MEPlayerItem zamanlayıcısı 10 Hz. `finished(error:)` gerçek hata metnini Playback Stats'a yazıyor.
- **2.33:** AirPlay altyazıyı beklemeden başlıyor (önbellek hazır değilse okuma başlatılır; VTT parçası en çok 4 sn bekler).
- Ses: AirPlay'de AC3 5.1 → stereo AAC (Dolby kaybı). Freestyle hoparlörü stereo; soundbar kullanılırsa AC3'ü HLS'e kopyalama seçeneği düşünülebilir (Mac alıcısı AC3'ü çalmamıştı).

## 6m. 2.34 (20 Aralık 01:10)
- 2.33 Samsung'da: Playback Stats "AirPlay: HLS stream" ✓ (KSPlayer yaması çalıştı). "TV asked: master 4 · video 5 · seg 13 · subs 3/308" → Samsung altyazı listesini alıyor ve **tüm** VTT parçalarını baştan indiriyor (40. dakikadayken 308 parça).
- **Kullanıcı: 2.33'te Samsung'da her şey sorunsuz** (altyazı dahil, HLS hızlı başlıyor). Samsung altyazı sorunu = MP4 kopyaya düşme idi (KSPlayer yaması çözdü).
- **2.34:** altyazı listesi artık 1 dakikalık parçalar (`subtitlePieceLength = 60`, ~50 istek), cue yalnızca başladığı parçada. 2.34'te altyazı kaybolursa 2.33'teki segment başına VTT'ye (commit 6438148) geri dönülmeli.
- Hâlâ görünmüyorsa denenecekler: Samsung'un AirPlay ayarlarında "Altyazı ve Açıklamalı Altyazı" açık mı; X-TIMESTAMP-MAP / 10 sn kaydırmayı kaldırmak; cue ayarlarını kaldırmak.

## 6n. 2.35 (20 Aralık 10:00) — pil
- Kullanıcının pil ekranı (19 Aralık, eski sürümler 2.27–2.30): Fuad Player %21 (ekranda 53 dk, arka planda 28 dk), Infuse %7 (ekranda 17 dk, arka planda 51 dk). Farkın büyük kısmı o günkü hatalardan: AirPlay'de ekran açık kalıyordu (2.30'da düzeldi), Samsung'da her seferinde tüm bölüm MP4'e kopyalanıp sesi baştan sona dönüştürülüyordu (2.33'te düzeldi), ~800 altyazı isteği (2.34).
- **2.35:** MacRemote Bonjour araması AirPlay bitince ve alıcı Mac değilse 20 sn sonra duruyor (`stopBrowsing`; önceden hiç durmuyordu). Arka planda ticker 1 Hz.
- Karşılaştırma için kullanıcıdan 2.35 ile temiz bir günün pil ekranı istendi.
- Sıradaki pil fikirleri: Samsung'a AC3'ü dönüştürmeden kopyalamak (ses dönüştürme CPU'su), MP4/MOV'u yerelde AVPlayer ile oynatmak.

## 6o. 2.36 (20 Aralık 11:15) — Slovo Fuad Player'ın içinde
- Ücretsiz Apple ID'de 3 uygulama sınırı doldu (AltStore + Fuad Player + Slovo). Kullanıcı isteğiyle **Slovo (Lingo) Fuad Player'a gömüldü**: tek uygulama, ayrı "Slovo" sekmesi (tag 4) + Slovo widget'ı Fuad Player'ın uzantısı.
- Slovo kodu **github.com/Futik0007/lingo** reposunda kalıyor; build.yml onu `slovo/` olarak checkout ediyor (`.gitignore`'da). Slovo değişince: önce lingo'ya push (orası Swift 6 ile bağımsız Slovo'yu da derler), sonra `gh workflow run build.yml -R Futik0007/fuad-player` ile Fuad Player'ı yeniden derle.
- project.yml: iOS hedefi **26.0** (Slovo gerektiriyor), FuadPlayer hedefine `slovo/App` (SlovoApp.swift, Updater.swift, Assets hariç) + `slovo/Shared`, `SLOVO_EMBEDDED` koşulu, App Group `group.com.fuad.slovo` (Config/FuadPlayer.entitlements), `slovo://` URL şeması, ana ekran kısayolu "Slovo". Yeni hedef **SlovoWidget** (app-extension, Swift 6, bundle `com.futik0007.fuadplayer.slovowidget`, Config/SlovoWidget.entitlements). Sürüm artırırken iki MARKETING_VERSION da değişmeli.
- CI: IPA, entitlements gömülü **ad-hoc imza** (`codesign -s -`) ile paketleniyor; AltStore App Group'u buradan okuyor. AltStore grubu yeniden adlandırırsa Slovo `ALTAppGroups`'tan gerçek adı okuyor (lingo `Shared/Core/Store.swift`).
- Kod: `Sources/SlovoHost.swift` (model tembel oluşturuluyor, sekme yönlendirme, `MainSceneDelegate` kısayol), `AppDelegate.didFinishLaunching` → `SlovoHost.launched()`, `FuadPlayerApp` onOpenURL `slovo://` + scenePhase → `SlovoLifecycle`. `Library.current` statik referans.
- Ses: video açıkken (`Library.current?.nowPlaying != nil`) Slovo sesi oturumu değiştirmiyor (`Speaker.keepsHostSession`) ve arka planda süreci kapatmıyor (Slovo'nun "boştayken exit(0)" hilesi sadece video yokken).
- Slovo verisi: yeni kurulumda boş başlar; kullanıcı eski Slovo'dan aldığı yedeği Slovo sekmesi → Ayarlar → Yedek → "Yedekten geri yükle" ile yükleyecek. Otomatik yedek `Documents/Slovo-yedek.json` (Fuad Player'ın Belgeler klasörü).
- Derleme ilk denemede başarılı (build 47). Telefonda test bekleniyor: widget, hoparlör düğmesi, kısayol, yedekten geri yükleme.

## 6p. 2.37 (20 Aralık 16:30) — pil: Dolby'yi TV'ye dönüştürmeden gönder
- Kullanıcının 20 Aralık pil ekranları (12:47 / 14:10 / 14:37): Fuad Player 16 dk ekranda + 40 dk arka planda (gece 00–01 AirPlay testleri, eski sürümler 2.30–2.34) ≈ %13; Infuse 6 dk + 2 sa 38 dk ≈ %11 (12:47'de). Dakika başına Fuad Player hâlâ ~2–3 kat. 2.35 düzeltmelerinden sonra temiz gün ölçümü bekleniyor.
- **2.37:** HLS'te AC3/E-AC3 ses artık TV'ye olduğu gibi kopyalanıyor (CODECS `ac-3`/`ec-3`, ADTS yok, dönüştürme yok) → telefonda ses çözme+AAC kodlama yok, TV 5.1 alıyor. Mac'e (cihaz adında "mac" ya da MacRemote eşleşmesi) her zaman AAC. Ayar: Settings → Audio → "Dolby to TVs over AirPlay" (varsayılan açık; TV'de ses yoksa kapat). Playback Stats AirPlay satırında "Dolby sound / AAC sound / AAC (converted)".
- Not: Samsung'da cihaz adı `AVAudioSession` portName'den "AirPlay" olarak geliyor (gerçek ad değil); Mac ayrımı bu yüzden sınırlı.
- Sıradaki pil fikri: her segmentte dosyayı yeniden açıp `find_stream_info` yapmak yerine okuyucuyu segmentler arasında saklamak.

## 6q. 2.38 (20 Aralık) — pil: Infuse farkı taraması
- İleri sarma: bizde `isAccurateSeek = false` (en yakın anahtar kareye atlar → anında), Infuse tam kareye gider (anahtar kareden çözer → bekletir). Pil farkı değil, sadece hassasiyet.
- Okuma zaten kesik kesik: KSPlayer 30 sn dolunca durur, 15 sn'ye inince devam eder.
- **KSPlayer yaması 5:** `KSPlayerLayer` zamanlayıcısı kilit ekranı süresini saniyede 10 kez yazıyordu (her yazım sistemin medya servisini uyandırıyor). Kaldırıldı; PlayerModel süre+hızı oynat/duraklat'ta ve `tick()` içinde sıçrama (>1,5 sn, sarma/hız değişimi) olunca yazıyor, iOS gerisini kendisi sayıyor.
- `Library.progress` artık @Published değil (willSet + `quietProgress`): oynatma sırasındaki 10 sn'lik kayıtlar (`saveProgress(quiet: true)`) arkadaki kütüphaneyi yeniden çizmiyor; kapanışta normal kayıt yayınlıyor.
- AirPlay ön hazırlığı (altyazı önbelleği + HLS oturumu) `.background` QoS'ta (verimlilik çekirdekleri) ve yalnızca son 30 günde AirPlay kullanıldıysa (`AppSettings.lastAirPlay`, startAirPlay'de yazılıyor).
- 2.37 hatası düzeltildi: ön hazırlık `dolby: false` anahtarıyla yapılıyordu, TV'ye başlarken `dolby: true` arandığı için hazır oturum kullanılmıyordu. Artık ön hazırlık `settings.airPlayDolby` ile.

## 6r. 2.39 (20 Aralık) — Skip Intro / Recap / Credits (Infuse 8.4 gibi)
- Infuse kendisi tespit etmiyor: 8.4'ten beri iki ücretsiz topluluk veritabanını soruyor — **TheIntroDB** (`api.theintrodb.org/v4/media`, tvdb/tmdb/imdb id + season/episode + duration_ms; intro/recap/credits/preview dizileri, start_ms/end_ms; intro start null = baştan, credits end null = sona kadar, end 0 = yok; anonim 30 istek/10 sn) ve **IntroDB** (`api.introdb.app/segments`, imdb_id + season/episode veya is_movie; intro/recap/outro, start_sec/end_sec). Infuse işaretleri oynatma başlarken çekip 30 gün saklıyor.
- `Sources/SkipMarkers.swift`: ikisini paralel sorar, tür başına önce TheIntroDB sonra IntroDB; geçersizleri atar (ters, <3 sn, süreyi aşan, bölümün %30'undan uzun intro); credits+preview birleşir. Disk önbelleği `Caches/SkipMarkers/<md5(relativePath)>.json`: bulunan 30 gün, bulunamayan 1 gün; ağ yoksa kaydetmez.
- Kimlikler: `MediaMetadata` artık `tvdbID/tmdbID/imdbID` tutuyor (TVmaze `externals`, TMDB `external_ids` / film `imdb_id`). Eski kayıtlarda yoksa `MetadataStore.externalIDs(queries:)` TVmaze'den tek istekle bulur.
- PlayerModel: `loadOnlineMarkers()` readyToPlay'de (dosya başına bir kez, motor değişiminde tekrar yok). Dosyanın bölüm adları (Intro/Credits) önce gelir, yoksa çevrimiçi işaretler. Yeni tür `.recap` ("Skip Recap", Skip Intros ayarına bağlı). Playback Stats'ta "Skip markers" satırı (kaynak / "not in the databases yet" / "show not identified").
- Varsayılan: Skip Intros ve Skip Credits **Auto (Delay)** (yeni anahtarlar `skipIntros.v2`/`skipCredits.v2`): düğme sağ altta 5 sn geri sayımla çıkar, sonra atlar. Üst çubukta ⏭ (forward.end.circle) düğmesi ikisini birden otomatik ↔ sadece düğme yapar (`AppSettings.autoSkip`).
- Filmler: kimlik sadece TMDB anahtarı varsa (iTunes'tan gelen filmde id yok).

## 6s. AltStore kaynağı (21 Aralık)
- AltStore "Update" düğmesini sadece bir kaynaktan (source) kurulan uygulamalar için gösteriyor; URL ile kurulan uygulama "Sideloaded" görünür ve güncelleme almaz.
- CI artık `apps.json` (AltStore source) üretiyor: `.github/scripts/altstore_source.py` (sürüm, build = run_number, boyut, tarih, entitlements `Config/*.entitlements`'tan, privacy Info.plist'lerdeki `*UsageDescription`'dan, ikon `Sources/Assets.xcassets/AppIcon.appiconset/icon-1024.png`). İndirme URL'si `releases/download/latest/FuadPlayer.ipa`.
- Yayın: "latest" sürümüne de ekleniyor ve ayrı `altstore` dalına force-push ediliyor. **Kaynak adresi:** `https://raw.githubusercontent.com/Futik0007/fuad-player/altstore/apps.json`.
- AltStore IPA'yı kaynakla karşılaştırıyor (sürüm, build, entitlements, privacy): yeni bir izin/usage description eklenirse betik otomatik yazar.
- Not: sadece build.yml değişen commit'ler push ile derlenmez (paths-ignore); `gh workflow run build.yml` ile tetiklenir.

## 6t. 2.40 (21 Aralık)
- AltStore'un OPEN düğmesi uygulamayı `altstore-<bundle id>://` bağlantısıyla açıyor; `onOpenURL` bunu dosya sanıp "Couldn't open ." gösteriyordu. Artık sadece `url.isFileURL` olanlar `Library.handleOpened`'a gidiyor (slovo:// ayrı).
- Kullanıcı kaynağı ekledi, Fuad Player kaynağa bağlandı ("Fuad" geliştirici, OPEN). App ID: 6/10 (AltStore 2, Fuad Player 2, eski Slovo 2 — eski Slovo'nunkiler ~27 Aralık'ta düşer).

## 6u. 2.41 (22 Aralık) — DENEME: görüntü TV'de, ses iPhone'da
- Amaç: normal AirPlay kalitesinde (yeniden kodlama yok) görüntü TV'ye, ses telefona / AirPods'a. Varsayılan kapalı (`airPlaySoundOnPhone`). **Telefonda henüz denenmedi**; iOS'un izin vereceği kesin değil.
- HLS: aynı oturumun üç hali — `master…` (hepsi), `v-master…` (sadece görüntü, TV), `a-master.m3u8` (sadece ses, telefon). `HLSSession.Part`, segment önbellek anahtarı "<ön ek><n>".
- `Sources/PhoneSound.swift`: ikinci AVPlayer (allowsExternalPlayback=false) a- akışını çalar, TV oynatıcısının saatini izler: >0,35 sn fark → ileriye tam seek + `setRate(time:atHostTime:)`; küçük kayma → hız en çok ±%4. Eşitken saniyede 1 kontrol.
- iOS'un belgeli bir "sesi ayır" düğmesi yok. `PhoneSoundMethod`: 1 playAndRecord (AirPlay izni yok), 2 multiRoute, 3 ambient (ekran kilitlenince susar), 4 değiştirme (sadece elle). Otomatik: 1→2→3, her birinden sonra 4 sn TV görüntüsü (`isExternalPlaybackActive`) ve ses yolu kontrol edilir; hiçbiri olmazsa ses TV'ye döner.
- KSPlayer yaması 6: `KSOptions.keepsAudioSession` true iken `setAudioSession()` dokunmaz. Bu sırada `checkAirPlayRoute` ses yoluna bakmaz; AirPlay'in bittiğini `checkPhoneSound` (TV görüntüsü 3 sn yok) anlar.
- Arayüz: AirPlay sırasında sağ altta "TV / iPhone" menüsü; dişli → Audio: AirPlay Sound, iPhone Sound Delay (50 ms), iPhone Sound Method. Playback Stats: "Phone sound", "Phone method" satırları (hangi yöntem neden olmadı).
- **Sonuç (kullanıcı, 22 Aralık 01:21, Freestyle 2, 2.41):** 1, 2 ve 3 üçü de "TV picture lost" → ses yolu AirPlay'den ayrılınca iOS TV görüntüsünü de kesiyor; ses TV'ye geri döndü (geri dönüş çalışıyor). 4 (elle) henüz denenmedi. Eksik: ayar açık kaldığı için her AirPlay'de denemeler tekrarlanır; hepsi başarısız olunca `airPlaySoundOnPhone` kapatılmalı.
- iOS izin vermezse B planı: Samsung'a AirPlay yerine DLNA (TV dosyayı kendisi oynatır, sesi kısılır); iOS ses yolu hiç karışmaz, eşitleme daha kaba.

## 6v. 2.42 (22 Aralık) — TV'ye DLNA sorusu
- Amaç: "ses iPhone'da" için B planı (DLNA) Freestyle 2'de mümkün mü? `Sources/TVProbe.swift` sadece okur: SSDP M-SEARCH (yalnız TV'nin IP'sine), `:9197/dmr` cihaz tanımı, `GetProtocolInfo`, `:8001/api/v2/` model adı. TV'nin IP'si AirPlayServer'a gelen bağlantıdan (`receiverIP`).
- Playback Stats → "TV DLNA" satırı: "DLNA yes :port/yol · mkv+mp4…" → DLNA yolu yazılabilir; "DLNA no answer" → bu TV'de olmaz. Sadece istatistik açıkken, TV başına bir kez sorulur.
- "Ses iPhone'da" denemeleri başarısız olunca ayar kendiliğinden TV'ye döner (her AirPlay'de gidip gelme olmaz).
- Not: Claude'un Mac'teki kabuğu ev ağına çıkamıyor (proxy 403); ağ testleri uygulamanın içinden yapılmalı.

## 6w. 2.43 (22 Aralık) — görüntü TV'de, ses iPhone'da: DLNA (TVCast)
- 2.42 sonucu (kullanıcı): Freestyle 2 `SP-LFF3CLAXXTK · DLNA yes :9197/dmr · mkv+mp4+ts`. 2.41'deki AirPlay denemeleri (PhoneSound, v-/a- HLS halleri) **silindi**; 6u artık geçmiş.
- Akış: AirPlay sırasında sağ alttaki "TV" menüsü → "Sound on iPhone / AirPods" → `startCast`: `DLNARenderer.find(ip)` (IP: `AirPlayServer.receiverIP`), `LocalSound.enter()` (playAndRecord, AirPlay'siz oturum → AirPlay biter, KSMEPlayer aynı yerden devam eder), `TVCast`.
- `Sources/DLNARenderer.swift`: SSDP/HTTP (BSD soket), SetAVTransportURI (DIDL + `sec:CaptionInfoEx`), Play/Pause/Stop/Seek, GetPositionInfo, sessize alma (olmazsa ses 0) ve geri alma.
- `Sources/TVCast.swift`: TV dosyayı kendisi oynatır (dönüştürme yok, sessiz), telefon aynı dosyanın sadece sesini çalar (video izi kapalı). TV saati tam saniye verdiği için `TVClock` aralık daraltır (simülasyon: 2–3 sn'de hazır, hata ~10–35 ms; TV gecikmesi sabitse `phoneSoundDelayMs` ile düzeltilir). Büyük fark: telefon bekler (`held`), küçük fark: hız ±%5. TV kumandasındaki duraklat/oynat telefona yansır. >30 sn duraklamadan sonra dosya yeniden açılır.
- Altyazı: seçilen altyazı `.srt` olarak (`AirPlayServer.castURL`, `CaptionInfo.sec` başlığı). Resim altyazı (PGS) gönderilemez. MKV içindeki altyazıyı TV'nin kendisi de gösterebilir.
- Sadece 1× hız. Bitince TV durur, sesi geri açılır, `LocalSound.leave()` → iOS genelde AirPlay'e kendisi döner. AirPlay listesi açılınca da oturum geri verilir (`airPlayListOpens`).
- Uygulama zorla kapatılırsa TV sessiz kalabilir (kumandadan ses aç).
- **Telefonda/TV'de henüz denenmedi.** Playback Stats: "TV picture" (durum, TV saati ±ms, gap) ve "Phone sound" (neden bitti).

## 6x. 2.44 (22 Aralık) — sesi AirPlay'den ayırma
- Kullanıcı (2.43): iPhone seçince projektör bir an "sadece ses" ekranını gösterip normale dönüyor. Tahmin (günlük görülmedi): görüntü bitiyor ama ses yolu AirPlay hoparlörü olarak kalıyor.
- `LocalSound.enter()` artık önce oynatma durdurulup sırayla deniyor, her adımda ses yolunu kontrol ediyor: a) oturumu kapat + playAndRecord, b) hoparlörü zorla, b2) zorlamayı kaldır (AirPods için), b3) yine zorla, c) multiRoute, d) videoRecording modu + hoparlör. Sonuç Playback Stats "Phone sound" satırında (`a→AirPlay b→Speaker …`).
- Yayın sırasında iOS sesi yeniden AirPlay'e alırsa en çok 3 kez geri alınır.
- Telefonda henüz denenmedi. Hepsi AirPlay'de kalırsa sonraki seçenek: AirPlay'e hiç bağlanmadan doğrudan DLNA ile başlatmak (TV'nin IP'si kayıtlı).

## 6y. 2.45 (22 Aralık) — AirPlay'den çıkışı kullanıcı yapıyor
- 2.44 sonucu (Playback Stats): `a→AirPlay b→AirPlay c→AirPlay d→AirPlay`. **Uygulama sesi AirPlay'den alamıyor**, hangi oturum ayarı olursa olsun. `LocalSound` silindi; bu yolu tekrar deneme.
- Yeni akış: "TV" menüsü → "Sound on iPhone / AirPods" → Apple'ın AirPlay listesi kendiliğinden açılır (`AirPlayButton.open()`, AVRoutePickerView içindeki düğme) → kullanıcı iPhone/AirPods seçer → ses yolu telefona gelince `checkAirPlayRoute` `castPending`'i görüp `beginCast` yapar (DLNA).
- AirPlay'siz başlatma: DLNA'lı TV bir kez görülünce `AppSettings.castTV` (IP + ad) saklanır; oynatıcıda "tv" simgesi → "Picture on …, sound here". IP değişirse bir kez AirPlay yapmak yeniden öğretir.
- Moddayken menü: "Sound on the TV too (AirPlay)" listeyi açar; TV seçilince mod biter, AirPlay devralır. "Everything back on the iPhone" TV'yi durdurur.
- Moddayken `KSOptions.keepsAudioSession = true` (KSPlayer'ın long-form ayarı sesi son TV'ye kaçırmasın).
- DLNA oynatma kısmı (TVCast) hâlâ TV'de hiç denenmedi; 2.43/2.44'te oraya gelinemedi.

## 7. Mac servisi — iPhone bağlantısı (repoda: `iphone-link/`, ayrıntı `iphone-link/README.md`)
- `link.sh` + `com.fuad.iphonelink.plist` (LaunchDaemon, 60 sn'de bir). Kurulum/güncelleme Terminal'de tek satır: `curl -fsSL https://raw.githubusercontent.com/Futik0007/fuad-player/main/iphone-link/install.sh | bash` (şifreyi kullanıcı girer). `uninstall.sh`, `geri-getir.sh` aynı şekilde.
- 19 Aralık: 2.18 güncellemesi Finder'da telefon görünmezken geldi; kayıtta 13:31:42 usbmuxd yeniden başlatma → 13:32:44 "reachable again", yani servis işe yarıyor. Ama v1 günde ~140 kez yeniden başlatıyordu → **v2** yazıldı (3 dk bekleme, 15 dk kararlılık şartı, AltServer meşgulken / iPhone Mirroring açıkken dokunmaz). Kullanıcı v2'yi kurdu mu, kaydı bir gün sonra kontrol et.
- Kayıt okumak için: oturuma `/private/var/log` sadece-okuma izni istenebilir (device_request_folder_access), `$HOME/mnt/log/fuad-iphone-link.log`.
- Mac'teki `Fuad Player/iPhone Link/` klasörü eski v1 kopyası; ona yazılmıyor.
- Bilinmesi gereken: iOS Wi-Fi senkronu yalnızca telefon **kilidi açıkken veya şarjdayken** duyurur. Mac'te VPN açıksa telefon bulunamaz. iPhone Mirroring açıkken de telefon listeden düşebilir.

## 8. Çalışma kuralları
- Şifre, 2FA, kodları kullanıcı kendisi girer; asla yazma. Hesap açma.
- **Tek kaynak GitHub repo** (19 Aralık 2026'dan itibaren). Devir notu bu dosya (`HANDOFF.md`, repo kökü); her sürümde burada güncelle. Mac'teki `Fuad Player` klasörüne artık **yazma** (oradaki eski HANDOFF.md kopyası güncel değil).
- iPhone Mirroring'i sadece telefon boştayken kullan, bitince kapat. Kullanıcı bir aracı reddederse dur ve bekle.
- Diğer proje: **Rilke German** (PWA, `Futik0007/rilke-german`, Cloudflare Pages) bitti. Başka bir sohbet de oraya push yapıyor; push'tan önce fetch + fast-forward.

## 6z. Fuad Sign: AltServer'sız imzalama (28 Aralık)
- 25 Aralık'ta Apple AltServer/SideStore girişlerini reddetmeye başladı (-20970, altstoreio/AltStore#1922). Çözüm: Xcode'un kendi hesabıyla imzalama. Kullanıcı isteği: "altserver ve altstore kapasite ve kalitesinde sistem olması otomatik".
- `sideload/`: `engine.py` (indir, imzala, `devicectl` ile kur; boş bir "Stub" projesi derleyip Xcode'a 7 günlük profil aldırır, önbellekteki eski profili kenara koyar), `main.swift` (menü çubuğu uygulaması, yarım saatte bir ve uyanınca `cycle`), `install.sh`, `itorrent.sh` (ilk elle kurulum betiği). CI: `sideload-test.yml` → "sideload" sürümü. Build IPA bunlarda çalışmaz (paths-ignore).
- Xcode takımı `4PY5QY799Y` (ücretsiz). iTorrent `com.futik0007.itorrent` olarak kullanıcının telefonuna kuruldu (28 Aralık, elle betikle; süre 4 Ocak).
- Fuad Player AltStore'un verdiği kimlikle (`com.futik0007.fuadplayer.4PY5QY799Y`, telefonda doğrulandı: aynı Apple ID, gmail = mail.ru hesabı) üstüne yazılır ki veriler kalsın.
- **App Group yok:** ücretsiz hesapta `xcodebuild` App Group'u boş bırakıyor (profil `[]`). Bu yüzden 2.46'dan itibaren motor uygulama + widget'a ortak keychain grubu verir (`<takım>.com.futik0007.shared`, Info.plist `FSKeychainGroup`); Slovo verisi `Vault` (lingo `Shared/Core/Vault.swift`) içinde. İlk açılışta `Backup.restoreAfterMove()` Documents'taki `Slovo-yedek.json`'dan taşır. Test: lingo `vault-test.yml` (simülatör). Motor 2.46'dan eski Fuad Player'ı kurmaz.
- **28 Aralık akşamı:** 2.46 çıktı, kurulum adımları kullanıcıya verildi; kullanıcı "4'ü de tamam" dedi (sürüm, videolar, Slovo kelimeleri, widget). Ekran görüntüsü/günlük görülmedi. AltStore artık silinebilir. Açık kalan: Wi-Fi üzerinden kendiliğinden ilk yenileme.
- `FSKeychainGroup` varsa Fuad Player'ın güncelleme ekranı AltStore düğmesi yerine Fuad Sign'ı anlatır (2.46).
- Yenileme: 3 gün veya az kalınca ya da yeni sürüm çıkınca. Apple hatasından sonra 6 saat bekler. Sertifika iptal etmez (ikinci hesapta Xcode yeni sertifika açabilir); şifre istemez (Xcode → Settings → Accounts).
- Durum/günlük: `~/Library/Application Support/Fuad Sign/` (state.json, log.txt, config.json).

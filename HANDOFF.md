# Fuad Player — Devir Notu (Handoff)

Tarih: 18 Aralık 2026 · Son sürüm: **2.17** (commit `edc16b5`) · Dil: kullanıcıyla her zaman **Türkçe** konuş.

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

## 6b. Kullanıcının 2.17 sonrası bildirdiği eksikler (18 Aralık 17:21) — SIRADAKİ İŞLER
1. **Ayarlar panosunun boyutu ve konumu:** Kullanıcının gönderdiği Infuse ekran görüntüsündeki pano çok beğenildi, bizimki öyle değil. Infuse'da pano sağda, alttaki AirPlay/bölümler düğme grubunun hemen üstünde açılıyor. Kabaca ekran genişliğinin ~%30'u kadar geniş, büyük ve ferah satırları var (ikon + başlık + sağda ›), köşeleri çok yuvarlak cam görünümlü, kaydırma gerektirmeden 5 satırın hepsi görünüyor. Bizimkini (QuickMenu, PlayerMenus.swift, şu an `width: 320`, `maxHeight: 300`) aynı boyut ve konuma getir.
2. **AirPlay'e geçince video baştan başlıyor:** Kaldığı yerden devam etmeli. Muhtemel yer: `switchEngine` / `useAirPlayCopy` (PlayerModel.swift). Yeni options'ta `startPlayTime = now` veriliyor, ama AVPlayer (KSAVPlayer) bunu uygulamıyor olabilir. readyToPlay'de açıkça `seek(to: kaydedilen zaman)` yapılmalı.
3. **Ana ekrana dönerken mini oynatıcı (PiP) kendiliğinden açılıyor:** Bu olmamalı. PiP sadece kullanıcı mini oynatıcı düğmesine basınca açılmalı. `autoPiP` ayarını varsayılan olarak kapat, `canStartPictureInPictureAutomaticallyFromInline = false` yap.
4. **AirPlay MacBook'a çalışıyor, ama akıllı TV/projektöre (Samsung Freestyle 2) "cannot play" hatası veriyor:** Muhtemel sebepler:
   - AirPlay kopyası (MP4) içinde TV'nin çözemediği bir şey var: HEVC 10-bit, EAC3/DTS/FLAC/Opus ses ya da mov_text altyazı.
   - MP4'te `faststart` (moov başta) yok.
   - Samsung AirPlay alıcıları genelde H.264 + AAC (veya AC3) ile en güvenlisidir.
   - Çözüm önerisi: kopyada ses AAC/AC3 değilse AAC'ye dönüştür, `movflags=+faststart` ekle, altyazı varken sorun çıkıyorsa altyazısız dene. Teşhis için Oynatma Bilgisi ve log ile hangi codec'te düştüğüne bak.
   - Not: MP4/MOV dosyaları da doğrudan AVPlayer ile gidiyor; onların da Freestyle'da çalışıp çalışmadığını kontrol et.

## 7. Mac servisi — iPhone bağlantısı (`Fuad Player/iPhone Link/`, repoda değil, sadece Mac'te)
- `link.sh` + `com.fuad.iphonelink.plist` (LaunchDaemon, 60 sn'de bir, arka planda, düşük öncelik). Kurulum `Install.command`, kaldırma `Uninstall.command`.
- usbmuxd'ye sorar, telefonun lockdown portuna gerçekten bağlanmayı dener; cevap yoksa usbmuxd'yi yeniden başlatır. Geri çekilme: 2/4/8/16 dk, sonra 30 dk.
- Log: `/var/log/fuad-iphone-link.log`, durum: `/var/db/fuad-iphone-link.state`.
- `iPhone Geri Getir.command`: Finder'da eject edilen iPhone'u kablosuz geri getirir (AMPDevicesAgent + usbmuxd yeniden başlatma, Mac şifresi sorar). Henüz kullanıcı tarafından denenmedi.
- Bilinmesi gereken: iOS, Wi-Fi senkronu yalnızca telefon **kilidi açıkken veya şarjdayken** duyurur. Mac'te VPN açıksa telefon bulunamaz. iPhone Mirroring açıkken de telefon listeden düşebilir.

## 8. Çalışma kuralları
- Şifre, 2FA, kodları kullanıcı kendisi girer; asla yazma. Hesap açma.
- **Tek kaynak GitHub repo** (19 Aralık 2026'dan itibaren). Devir notu bu dosya (`HANDOFF.md`, repo kökü); her sürümde burada güncelle. Mac'teki `Fuad Player` klasörüne artık **yazma** (oradaki eski HANDOFF.md kopyası güncel değil).
- iPhone Mirroring'i sadece telefon boştayken kullan, bitince kapat. Kullanıcı bir aracı reddederse dur ve bekle.
- Diğer proje: **Rilke German** (PWA, `Futik0007/rilke-german`, Cloudflare Pages) bitti. Başka bir sohbet de oraya push yapıyor; push'tan önce fetch + fast-forward.

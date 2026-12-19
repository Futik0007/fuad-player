# Fuad iPhone Link

Mac'te arka planda çalışan küçük bir servis (LaunchDaemon). iPhone'u Wi-Fi üzerinden Mac'e bağlı tutar, böylece AltServer, Fuad Player güncellemelerini (ve 7 günlük imza yenilemesini) Finder'da telefon görünmese bile yapabilir.

Her dakika usbmuxd'ye (Mac'in iPhone bağlantı servisi) telefonu sorar ve telefonun lockdown portuna (62078) gerçekten bağlanmayı dener. Telefon uzun süre ulaşılamazsa usbmuxd'yi yeniden başlatır.

## Kurulum / güncelleme
Terminal'e yapıştır:
```
curl -fsSL https://raw.githubusercontent.com/Futik0007/fuad-player/main/iphone-link/install.sh | bash
```
Kaldırmak için `install.sh` yerine `uninstall.sh`, Finder'da "Çıkar" yapılmış telefonu geri getirmek için `geri-getir.sh`.

## v2 (19 Aralık 2026)
v1 günde ~140 kez yeniden başlatıyordu (telefon her kısa düşüşte hemen, geri gelince sayaç sıfırlanıyordu).
- Telefon **3 dakika** boyunca kesintisiz yoksa ilk yeniden başlatma. Kısa Wi-Fi boşlukları kendiliğinden düzelir.
- Bekleme 2, 4, 8, 16, sonra 30 dakika. Sayaç ancak telefon **15 dakika** kesintisiz ulaşılabilir kalınca sıfırlanır.
- **AltServer meşgulken** (kurulum/imza, CPU ≥ %3) veya **iPhone Mirroring açıkken** asla yeniden başlatmaz.
- Simülasyon: 5 dk kopup 3 dk geri gelen telefonda 3 saatte 22 → 8; 2 dk'lık kopmalarda 0.

## Dosyalar
| Dosya | Nereye kurulur |
|---|---|
| `link.sh` | `/Library/Application Support/FuadIPhoneLink/link.sh` |
| `com.fuad.iphonelink.plist` | `/Library/LaunchDaemons/` (60 sn'de bir, düşük öncelik) |
| Kayıt | `/var/log/fuad-iphone-link.log` · Durum: `/var/db/fuad-iphone-link.state` |

Bilinmesi gereken: iOS Wi-Fi bağlantısını yalnızca telefon **kilidi açıkken veya şarjdayken** duyurur. Mac'te VPN açıksa telefon bulunamaz.

# Fuad Mac Remote

Fuad Player Mac'e AirPlay ile oynatırken iPhone'dan **Mac'in sesini** (ses tuşları, sağ taraf kaydırma, üstteki ses çubuğu) ve **ekran parlaklığını** (sol taraf aşağı/yukarı kaydırma) ayarlamayı sağlar. Infuse'da yok.

Mac'te kullanıcı oturumunda çalışan küçük bir arka plan servisi (LaunchAgent). Bonjour ile `_fuadremote._tcp` olarak duyurulur, yalnızca yerel ağdan bağlantı kabul eder. Şifre gerekmez.

## Kurulum / güncelleme
```
curl -fsSL https://raw.githubusercontent.com/Futik0007/fuad-player/main/mac-remote/install.sh | bash
```
Kaldırma: `install.sh` yerine `uninstall.sh`.

- İkili dosya GitHub Actions'ta derlenir (`.github/workflows/mac-remote.yml`) ve `mac-remote` etiketli release'e yüklenir.
- Ses: varsayılan çıkış aygıtı (CoreAudio). Parlaklık: dahili ekran (DisplayServices).
- Protokol (satır başına bir komut): `GET`, `VOL 0.5`, `VOLSTEP +1` (1/16 adım), `BRIGHT 0.7`, `BRIGHTSTEP -1` → `STATE vol=… mute=… bright=…`
- Kayıt: `~/Library/Logs/fuad-mac-remote.log`

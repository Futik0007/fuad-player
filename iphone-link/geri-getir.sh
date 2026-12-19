#!/bin/bash
# Finder'da "Çıkar" (eject) yapılan iPhone'u kablo takmadan geri getirir. In Terminal:
#   curl -fsSL https://raw.githubusercontent.com/Futik0007/fuad-player/main/iphone-link/geri-getir.sh | bash
echo "iPhone geri getiriliyor… (telefonun kilidi açık olsun)"
# Finder'ın cihaz yardımcısını yeniden başlat (eject durumunu unutur)
killall AMPDevicesAgent 2>/dev/null
killall AMPDeviceDiscoveryAgent 2>/dev/null
# Cihaz bağlantı servisini yeniden başlat (Mac şifresi sorabilir)
sudo launchctl kickstart -k system/com.apple.usbmuxd 2>/dev/null || sudo killall -9 usbmuxd
sleep 8
echo "Tamam. Finder'da iPhone birkaç saniye içinde görünmeli."

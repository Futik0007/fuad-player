# KSPlayer 2.3.4 — Fuad Player patches

Kaynak: github.com/kingslay/KSPlayer, tag 2.3.4 (GPL-3.0). Sadece aşağıdaki değişiklikler var
(hepsi kodda `Fuad Player:` yorumuyla işaretli):

1. `AVPlayer/KSAVPlayer.swift` `updateStatus`: AirPlay TV'sinin (Samsung, LG) oynattığı HLS'te yerel
   iz yok; bu artık hata sayılmıyor (önceden `videoTracksUnplayable` → uygulama HLS'i bırakıp MP4 kopyaya
   düşüyordu: yavaş başlangıç, altyazı yok).
2. `AVPlayer/KSPlayerLayer.swift` `play()`: ekran kilidini (idle timer) artık uygulama yönetiyor.
3. `MEPlayer/AudioEnginePlayer.swift`: 1× hızda `AVAudioUnitTimePitch` bypass (pil).
4. `MEPlayer/MEPlayerItem.swift`: tampon kontrol zamanlayıcısı 20 Hz → 10 Hz (pil).

5. `KSPlayerLayer` timer: no longer writes `MPNowPlayingInfoCenter` elapsed time every 0.1 s (the app sets time + rate on changes; iOS extrapolates).
6. `KSOptions.keepsAudioSession`: while true, `setAudioSession()` leaves the audio session alone (sound on the phone during AirPlay, see `Sources/PhoneSound.swift`).

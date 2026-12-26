---
trigger: always_on
---

# SuperApp — Modül Mimarisi & Yapay Zeka Kesin Kuralları

## 1. DOKUNULMAZLAR VE SIFIR REGRESYON (KIRMIZI ÇİZGİLER)
- Mevcut modüllere (`Modules/FilmIzle/`, `Modules/KickIzle/`), mevcut ikonlara (`Assets.xcassets/AppIcon.appiconset`, `FilmIzleIcon.imageset`, `KickIzleIcon.imageset`), `codemagic.yaml` hattına ve çalışan çekirdek dosyalara (`Core/SuperAppMain.swift`, `Core/MiniAppModule.swift`, `Core/SuperAppRuntime.swift`) ASLA dokunma.
- Her yeni uygulama yalnızca `Modules/<ModulAdi>/` altında (`<ModulAdi>Module.swift` + `Sources/*.swift`) tam izole yaşamalıdır.
- Tek iOS hedefi (`SuperApp`, Bundle ID: `com.reckol17.superapp`) korunmalıdır: yeni modülde `@main` kullanma, Sideloadly ücretsiz 3 App ID sınırı nedeniyle ek target veya extension ekleme.
- Tek hedef içinde derlendiği için tüm Swift tipleri, View'lar, servisler, `Notification.Name` sabitleri ve yardımcılar modül önekiyle (ör. `Music...`, `Kick...`, `Film...`) veya modül namespace `enum` ile izole edilmelidir; sembol/isim çakışması yasaktır.
- Tıklamadan çalışmama ilkesi: kullanıcı ana ekrandaki karta dokunmadan (`onLaunch`) hiçbir ağ isteği, zamanlayıcı, soket veya arka plan servisi başlatma.

## 2. XCODEGEN, INFO.PLIST VE CODEMAGIC UYUMLULUĞU
- `Modules/` altındaki `.swift` dosyaları `project.yml` tarafından otomatik derlenir; modül dışı/örnek dosya bırakma, JSON/ses gibi ek kaynakları `project.yml` içindeki `SuperApp.sources` altına `buildPhase: resources` olarak ekle (`Modules/FilmIzle/sites.json` desenini izle).
- `project.yml` içindeki `SuperApp` ve `SuperAppTests` scheme, hedef ve imzasız derleme (`CODE_SIGNING_ALLOWED: "NO"`) ayarlarını bozma.
- `Info.plist` ve `project.yml` (`info.properties`) içindeki kritik anahtarları koru: `NSAllowsArbitraryLoads: true`, `NSAllowsLocalNetworking: true`, `CFBundleIconName: AppIcon`, `UILaunchScreen: {}`, `UIUserInterfaceStyle: Dark`, `NSFaceIDUsageDescription`.
- Müzik/ses veya arka plan medyası çalan modüllerde `UIBackgroundModes: [audio]` anahtarını hem `Info.plist` hem `project.yml` (`info.properties`) içine ekle.
- Ağır üçüncü parti SPM/CocoaPods paketleri ekleme; Codemagic'in ~2 dakikalık hızlı IPA derlemesini korumak için native iOS framework'lerini (`SwiftUI`, `AVFoundation`, `MediaPlayer`, `Network`, `Combine`) kullan.

## 3. LAUNCHER, TASARIM VE UI/UX STANDARDI
- Ana Launcher (`Core/SuperAppHomeView.swift`) koyu tema (`UIUserInterfaceStyle: Dark`), 2 sütunlu kart düzeni (`LazyVGrid`), `ModuleContainerView` ve `SuperAppRouter` Quick Actions yapısına %100 uyum sağla.
- Modülü sisteme bağlamak için yalnızca:
  1. `Modules/<ModulAdi>/<ModulAdi>Module.swift` içinde `MiniAppDescriptor` (`id`, `title`, `subtitle`, `systemImage`, `assetImage`, `gradientColors`, `onLaunch`, `onShutdown`) tanımla.
  2. `Core/AppRegistry.swift` içindeki `AppRegistry.modules` dizisine `<ModulAdi>Module.descriptor` ekle.
- `Assets.xcassets/` içine mevcut ikonları bozmadan `<ModulAdi>Icon.imageset` (`Contents.json` + görsel) ekle.
- Oynatıcı arayüzlerini sade ve simetrik tut: ana Oynat/Duraklat düğmesi dikey ve yatayda tam merkezde olsun; gereksiz sarma butonu kalabalığı yerine ekranın sol/sağ kenarında YouTube tarzı birikimli çift dokunma (±10 sn) veya temiz medya kontrolleri kullan.
- Safe area, çentik/Dynamic Island ve yön geçişlerini (`OrientationManager.shared.allowLandscape()` / `lockPortrait()`) doğru yönet; modülden çıkarken `onShutdown` + `NotificationCenter` zorunlu kapanış sinyaliyle tüm ses, video, timer, task ve yerel sunucuları anında durdur.
- Sonsuz "Yükleniyor" yasaktır: her ağ/oynatma ekranında 12–15 sn zaman aşımı, gerçek hata mesajı + "Tekrar Dene" butonu ve gerektiğinde kaynak/ağ durumunu gösteren küçük bir tanı (info) görünümü sağla.

## 4. WINDOWS'TAN iOS'A PORTLAMA KURALLARI (MÜZİK VE MEDYA)
- Windows projelerindeki Python, Node, Electron, WebView, `ffmpeg` veya `mpv` bağımlılıklarını iOS'a taşıma; iş mantığını ve API akışını saf Swift'e (`URLSession`, `AVPlayer`, `AVAudioEngine`, `SwiftUI`) portla.
- Ses ve müzik modülleri için zorunlu iOS standartları:
  - `AVAudioSession` (`.playback` kategorisi) ana thread'i bloklamadan arka planda aktive et; modülden çıkarken veya başka medya modülüne geçerken önceki oynatıcıyı tamamen durdur (ses çakışması yasak).
  - Kilit ekranı, Kontrol Merkezi ve Bluetooth/AirPods kontrolleri için `MPNowPlayingInfoCenter` (şarkı adı, sanatçı, albüm kapağı, süre/ilerleme) ve `MPRemoteCommandCenter` (play, pause, next, previous, seek) entegrasyonunu zorunlu kur.
  - Telefon çağrısı ve kulaklık çıkması gibi kesintileri (`AVAudioSession.interruptionNotification`, `AVAudioSession.routeChangeNotification`) yakalayıp oynatmayı güvenli duraklat/devam ettir.
  - Kuyruk/playlist yönetimi, kalıcı mini player çubuğu, tam ekran player geçişi, kapak görseli önbelleği ve akış kopunca otomatik yeniden bağlanma mekanizması ekle.

## 5. AĞ, PROXY, ÖNBELLEK VE SOĞUK BAŞLANGIÇ (COLD-START)
- Yerel proxy (`LocalProxyServer` / `KickLocalProxyServer` deseni) kullanan modüllerde soket/dinleyici `.ready` durumuna gelmeden ve session/header/cookie/referer bilgileri atomik yazılmadan `AVPlayer` başlatma.
- Modüller arası sabit localhost port çakışmasını önle: dinamik port (`0`) kullan veya `onLaunch`/`onShutdown` içinde sunucuyu temiz başlatıp kapat.
- Boş, hatalı veya eksik ağ yanıtlarını ASLA önbelleğe (cache) yazma; önbellek anahtarlarını versiyonla. Disk şişmesini önlemek için uygun yerlerde `URLSessionConfiguration.ephemeral` (`urlCache = nil`) kullan.
- Hataları `try?` ile sessizce yutma; gerçek HTTP durum kodunu, TLS/timeout veya parse hatasını loglanabilir/görünür tut.

## 6. YAPAY ZEKA (ANTIGRAVITY) ÇALIŞMA VE TOKEN TASARRUFU
- Göreve başlamadan önce yalnızca hedef modül ve entegrasyon dosyalarını (`Core/AppRegistry.swift`, `Core/MiniAppModule.swift`, `project.yml`) oku; tüm repoyu gereksiz tarama.
- Uzun süren canlı scraping/Python test döngülerine veya arka plan bekleme (polling) döngülerine ASLA girme.
- Windows ortamında Xcode/iOS Simulator bulunmadığı için yerelde `xcodebuild` çalıştırmayı deneme; Swift sözdizimi, tip güvenliği, `import`lar, `project.yml` dosya yolları ve erişim belirleyicilerini statik olarak titizlikle doğrula.
- Geçici `.py`/`.sh` betiklerini repoda bırakma; `sideloadlydaemon.log` ve `.env.*` dosyalarını ASLA git'e ekleme (`.gitignore` kurallarına uy).
- Farklı modül işlerini tek commit'te karıştırma; atomik commit at ve iş bitiminde en fazla 6–8 satırda net özet ver.

## 7. YENİ MODÜL EKLEME ZORUNLU KONTROL LİSTESİ (CHECKLIST)
- [ ] Modül `Modules/<ModulAdi>/` altında izole edildi (`@main` yok, mevcut modüllere dokunulmadı).
- [ ] Tüm tip, View, servis ve bildirim adları modül öneki/namespace ile çakışmasız tanımlandı.
- [ ] `Core/AppRegistry.swift` (`AppRegistry.modules`) içine `MiniAppDescriptor` eklendi.
- [ ] `Assets.xcassets/<ModulAdi>Icon.imageset` eklendi (`AppIcon`, `FilmIzleIcon`, `KickIzleIcon` korundu).
- [ ] `project.yml` ek kaynakları (`resources`) ve gerekirse `Info.plist` / `UIBackgroundModes: [audio]` güncellendi.
- [ ] `onLaunch` tembel başlatma ve `onShutdown` tam temizlik (ses/video/proxy/timer/task durdurma) doğrulandı.
- [ ] 12–15 sn zaman aşımı, hata + "Tekrar Dene" ve ses modüllerinde `AVAudioSession` + `MPNowPlayingInfoCenter` + `MPRemoteCommandCenter` doğrulandı.
- [ ] Statik Swift/yol doğrulaması yapıldı; geçici dosya, token veya `sideloadlydaemon.log` stage edilmedi.

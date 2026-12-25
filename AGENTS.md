# SuperApp — Yapay Zeka Geliştirme Kuralları (AGENTS)

Bu repo iOS 17+ (iPhone 13 uyumlu) modüler **SuperApp** ana uygulamasıdır.

## Zorunlu Kurallar

1. **Platform Ayrımı ve Tek iOS Çatısı:**
   - **Windows ve Mac uygulamaları ayrı klasörlerde geliştirilir. YALNIZCA iOS (iPhone) uygulaması yapılacağı zaman ayrı app açma; mevcut modüllere dokunmadan `SuperApp/Modules/` altına izole ekle, tıklamadan çalışmasın, çıkınca temizlensin, disk önbelleği şişirmesin.**
2. **İzole Modül Yapısı ve Kasma/Şişme Önleme:**
   - `Modules/FilmIzle/` veya diğer mevcut modülleri kullanıcı açıkça istemedikçe değiştirme.
   - Her yeni iOS alt uygulamasını kendi izole `Modules/<AppAdi>/` klasörüne koy.
   - Yeni modülde kesinlikle `@main` kullanma; ana giriş noktası yalnızca `Core/SuperAppMain.swift` dosyasıdır.
   - **Tıklamadan çalışmasın:** Modülün hiçbir kodu, ağ isteği, zamanlayıcısı veya arka plan servisi kullanıcı ana ekrandaki karta dokunmadan (`onLaunch`) başlamamalıdır.
   - **Çıkınca tam kapanma:** `MiniAppDescriptor` içine `onShutdown` ekle; ana menüye dönünce tüm ses/video, yerel sunucu ve ağ isteklerini anında durdurup bellek/tmp temizliği yap.
   - **Sıfır disk şişmesi:** Ağ isteklerinde `URLSessionConfiguration.ephemeral` kullan (`urlCache = nil`), diske gereksiz medya/afiş/önbellek yazma.
   - Ekran yönü ihtiyacı varsa `OrientationManager.shared.allowLandscape()` / `lockPortrait()` kullan; ana menü her zaman dikey kalır.
   - Modül içindeki tiplerin başka modüllerle isim çakışması yaratmamasına dikkat et (`enum <AppAdi>Module` veya modül ön eki kullan).
3. **Sadece `Core/AppRegistry.swift` Listesine Kaydet:**
   - Modül için `MiniAppDescriptor` oluştur (ör. `<AppAdi>Module.descriptor`) ve `Core/AppRegistry.swift` içindeki `modules` dizisine ekle (Quick Actions ve Face ID kilidi otomatik desteklenir).
   - Modül ek kaynak dosyası (JSON, ses vb.) içeriyorsa `project.yml` altındaki `resources:` bölümüne ekle (`Modules` altındaki `.swift` dosyaları otomatik derlenir).
   - `Info.plist` ve `project.yml` içindeki `UILaunchScreen: {}`, `NSFaceIDUsageDescription` ve mevcut izinleri koru.
4. **GitHub'a Pushla ve `.ipa` Dosyasını İndir:**
   - Değişiklikleri `Reckol17/SuperApp` reposuna (`main` dalına) pushla (token veya gizli anahtarları asla commit etme).
   - GitHub Actions (`Build SuperApp Unsigned IPA`) iş akışının bitmesini bekle.
   - Üretilen `SuperApp-unsigned.ipa` dosyasını `build/SuperApp-unsigned.ipa` konumuna indir ve kullanıcıya sadece tam `.ipa` dosya yolunu bildir.

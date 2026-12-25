# SuperApp — Yapay Zeka Geliştirme Kuralları (AGENTS)

Bu repo iOS 17+ (iPhone 13 uyumlu) modüler **SuperApp** ana uygulamasıdır.

## Zorunlu Kurallar

1. **Asla ayrı iOS projesi veya ayrı uygulama açma.**
   - Kullanıcı yeni bir iOS uygulaması/özelliği istediğinde bunu her zaman bu `SuperApp` reposu içine yeni bir modül olarak ekle.
2. **Mevcut modüllere ve çalışan çekirdeğe dokunma.**
   - `Modules/FilmIzle/` veya diğer mevcut modülleri kullanıcı açıkça istemedikçe değiştirme.
   - Her yeni alt uygulamayı kendi izole `Modules/<AppAdi>/` klasörüne koy.
   - Yeni modülde kesinlikle `@main` kullanma; ana giriş noktası yalnızca `Core/SuperAppMain.swift` dosyasıdır.
   - Modül içindeki tiplerin/dosyaların başka modüllerle isim çakışması yaratmamasına dikkat et (gerekirse `enum <AppAdi>Module` veya modül ön eki kullan).
3. **Sadece `Core/AppRegistry.swift` listesine kaydet.**
   - Modül için `MiniAppDescriptor` oluştur (ör. `<AppAdi>Module.descriptor`) ve `Core/AppRegistry.swift` içindeki `modules` dizisine ekle.
   - Modül ek kaynak dosyası (JSON, ses vb.) içeriyorsa `project.yml` altındaki `resources:` bölümüne ekle (`Modules` altındaki `.swift` dosyaları otomatik derlenir).
   - `Info.plist` ve `project.yml` içindeki `UILaunchScreen: {}` ve mevcut izinleri koru.
4. **GitHub'a pushla ve `.ipa` dosyasını otomatik indir.**
   - Değişiklikleri `Reckol17/SuperApp` reposuna (`main` dalına) pushla (token veya gizli anahtarları asla commit etme).
   - GitHub Actions (`Build SuperApp Unsigned IPA`) iş akışının bitmesini bekle.
   - Üretilen `SuperApp-unsigned.ipa` artifact'ını bilgisayara (`build/SuperApp-unsigned.ipa`) indir ve kullanıcıya sadece `.ipa` dosya yolunu bildir.

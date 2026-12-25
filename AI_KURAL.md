# AI_KURAL — SuperApp Modül Ekleme ve Yayınlama Kuralı

Herhangi bir yapay zeka asistanı bu projede çalışırken aşağıdaki kurallara eksiksiz uymalıdır:

1. **Platform ve Tek iOS Çatısı Kuralı:** Windows ve Mac uygulamaları ayrı klasörlerde geliştirilir. YALNIZCA iOS (iPhone) uygulaması yapılacağı zaman ayrı app açma; mevcut modüllere dokunmadan `SuperApp/Modules/` altına izole ekle, tıklamadan çalışmasın, çıkınca temizlensin, disk önbelleği şişirmesin.
2. **İzole Modül Yapısı:** Yeni iOS uygulamasını `Modules/<AppAdi>/` klasörüne yaz. `@main` kullanma. Mevcut modüllere (ör. `Modules/FilmIzle/`) dokunma.
3. **Kasma ve Şişme Önleme:**
   - Tıklamadan hiçbir modül kodu/ağı/servisi çalışmasın (`onLaunch` ile başlat).
   - Modülden çıkınca (`onShutdown`) video, ses, yerel proxy ve tüm ağ istekleri anında durdurulup geçici dosyalar/bellek temizlensin.
   - Disk önbelleği `0` kalsın (`URLSessionConfiguration.ephemeral`, `urlCache = nil`); gereksiz yerel medya/afiş kaydı tutma.
4. **Kayıt Noktası:** Yeni modülü yalnızca `Core/AppRegistry.swift` içindeki `AppRegistry.modules` listesine ekle (Quick Actions, sabit çıkış kontrolü ve Face ID kart kilidi otomatik uygulanır).
5. **Tam Ekran, İzinler ve İkon:** `Info.plist` ve `project.yml` içindeki `UILaunchScreen: {}`, `NSFaceIDUsageDescription` ve `Assets.xcassets/AppIcon.appiconset` ayarlarını bozma.
6. **Otomatik Derleme ve İndirme:** İşin bitince değişiklikleri `Reckol17/SuperApp` GitHub reposuna pushla (tokenları asla commit etme), GitHub Actions derlemesinin tamamlanmasını bekle ve `SuperApp-unsigned.ipa` dosyasını `build/SuperApp-unsigned.ipa` konumuna indir.

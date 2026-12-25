# AI_KURAL — SuperApp Modül Ekleme ve Yayınlama Kuralı

Herhangi bir yapay zeka asistanı bu projede çalışırken aşağıdaki kurallara eksiksiz uymalıdır:

1. **Tek Çatı (SuperApp):** Kullanıcı yeni bir iOS uygulaması isterse asla ayrı proje/app oluşturma; doğrudan `C:\Users\Administrator\Desktop\KODLAR\SuperApp` içine modül olarak ekle.
2. **İzole Modül Yapısı:** Yeni uygulamayı `Modules/<AppAdi>/` klasörüne yaz. `@main` kullanma. Mevcut modüllere (ör. `Modules/FilmIzle/`) dokunma.
3. **Kayıt Noktası:** Yeni modülü yalnızca `Core/AppRegistry.swift` içindeki `AppRegistry.modules` listesine ekle.
4. **Tam Ekran ve İkon:** `Info.plist` ve `project.yml` içindeki `UILaunchScreen: {}` ayarını ve `Assets.xcassets/AppIcon.appiconset` ikon bağlamasını bozma.
5. **Otomatik Derleme ve İndirme:** İşin bitince değişiklikleri `Reckol17/SuperApp` GitHub reposuna pushla (`.gitignore` ile tokenları koru), GitHub Actions derlemesinin tamamlanmasını bekle ve `SuperApp-unsigned.ipa` dosyasını otomatik olarak `build/SuperApp-unsigned.ipa` konumuna indir.

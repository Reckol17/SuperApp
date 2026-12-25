import Foundation

enum AppRegistry {
    /// Yeni bir modül eklendiğinde sadece `Modules/<AppAdi>/` klasörünü oluştur
    /// ve modülün descriptor'ını bu listeye ekle. Mevcut modüllere dokunma.
    static let modules: [MiniAppDescriptor] = [
        FilmIzleModule.descriptor,
        KickIzleModule.descriptor
    ]
}

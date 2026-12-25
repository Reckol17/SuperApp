import SwiftUI
import UIKit

// MARK: - Ephemeral Zero-Disk Async Image Loader

final class KickEphemeralImageLoader: ObservableObject {
    @Published var image: UIImage?
    private var task: URLSessionDataTask?
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 10
        cfg.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: cfg)
    }()

    func load(urlString: String) {
        cancel()
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 10)
        req.setValue(kKickUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://kick.com/", forHTTPHeaderField: "Referer")
        let t = Self.session.dataTask(with: req) { [weak self] data, _, _ in
            guard let d = data, let img = UIImage(data: d) else { return }
            DispatchQueue.main.async {
                self?.image = img
            }
        }
        task = t
        t.resume()
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    deinit {
        cancel()
    }
}

private struct KickRemoteImage: View {
    let urlString: String
    @StateObject private var loader = KickEphemeralImageLoader()

    var body: some View {
        ZStack {
            Color(white: 0.12)
            if let img = loader.image {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "play.tv")
                    .font(.title3)
                    .foregroundColor(.white.opacity(0.22))
            }
        }
        .onAppear { loader.load(urlString: urlString) }
        .onChange(of: urlString) { newURL in loader.load(urlString: newURL) }
        .onDisappear { loader.cancel() }
    }
}

// MARK: - VOD Playback Launcher Coordinator

final class KickPlaybackCoordinator: ObservableObject {
    @Published var isExtracting = false
    @Published var extractStage = "1/3 Kanal/API doğrulanıyor"
    @Published var errorMessage: String?
    @Published var activeStream: KickStreamResult?

    private var lastVOD: KickVODItem?
    private var extractionGeneration = 0
    private var timeoutWorkItem: DispatchWorkItem?

    func launch(vod: KickVODItem) {
        lastVOD = vod
        extractionGeneration &+= 1
        let myGen = extractionGeneration
        errorMessage = nil
        isExtracting = true
        extractStage = "1/3 Kanal/API doğrulanıyor"

        timeoutWorkItem?.cancel()
        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self = self, self.extractionGeneration == myGen, self.isExtracting else { return }
            self.isExtracting = false
            self.errorMessage = "15 sn zaman aşımı (\(self.extractStage)). Tekrar dene."
        }
        timeoutWorkItem = timeoutWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 15.0, execute: timeoutWork)

        let preferredQuality = KickWatchHistoryStore.shared.getPreferredQuality()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                DispatchQueue.main.async {
                    guard self.extractionGeneration == myGen else { return }
                    self.extractStage = "2/3 Akış/Proxy hazırlanıyor"
                }
                let extracted = try KickService.shared.extractVODStream(
                    slug: vod.channelSlug,
                    uuid: vod.uuid,
                    sourceHint: vod.source
                )
                guard KickLocalProxyServer.shared.ensureRunning() else {
                    throw KickServiceError.networkFailure("Yerel HLS proxy başlatılamadı.")
                }
                let chosen = KickHLSParser.chooseVariant(from: extracted.variants, preferredQuality: preferredQuality)
                let sid = KickLocalProxyServer.shared.registerSession(
                    variants: extracted.variants,
                    chosen: chosen,
                    directMediaURL: extracted.variants.isEmpty ? extracted.masterURL : nil
                )
                guard let proxyURL = KickLocalProxyServer.shared.masterURL(for: sid) else {
                    throw KickServiceError.networkFailure("Proxy URL oluşturulamadı.")
                }
                let resumeSec = KickWatchHistoryStore.shared.getResumeSeconds(watchKey: vod.uuid)
                let meta: [String: Any] = [
                    "uuid": vod.uuid,
                    "channel_slug": vod.channelSlug,
                    "title": vod.title,
                    "thumbnail": vod.thumbnail,
                    "created_at": vod.createdAt,
                    "category": vod.category,
                    "duration": vod.durationSec,
                    "views": vod.views
                ]
                KickWatchHistoryStore.shared.saveProgress(
                    watchKey: vod.uuid,
                    position: max(10, resumeSec),
                    duration: vod.durationSec,
                    meta: meta
                )
                let result = KickStreamResult(
                    uuid: vod.uuid,
                    channelSlug: vod.channelSlug,
                    title: vod.title,
                    masterURL: extracted.masterURL,
                    proxyURL: proxyURL,
                    sessionID: sid,
                    variants: extracted.variants,
                    chosenLabel: chosen?.label ?? preferredQuality,
                    meta: meta
                )

                DispatchQueue.main.async {
                    guard self.extractionGeneration == myGen else { return }
                    self.timeoutWorkItem?.cancel()
                    self.extractStage = "3/3 Oynatıcı bağlanıyor"
                    self.isExtracting = false
                    self.activeStream = result
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.extractionGeneration == myGen else { return }
                    self.timeoutWorkItem?.cancel()
                    self.isExtracting = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func retryLast() {
        guard let vod = lastVOD else { return }
        launch(vod: vod)
    }

    func cancel() {
        extractionGeneration &+= 1
        timeoutWorkItem?.cancel()
        isExtracting = false
        activeStream = nil
    }
}

// MARK: - Root View (Direct Hype VOD Screen — Mac KickIzle Parity)

struct KickRootView: View {
    let onExit: () -> Void

    @StateObject private var coordinator = KickPlaybackCoordinator()
    @State private var historyTick = 0

    var body: some View {
        ZStack {
            NavigationStack {
                KickHypeHomeView(
                    coordinator: coordinator,
                    historyTick: $historyTick,
                    onExit: onExit
                )
            }
            .tint(KickTheme.kickGreen)
            .preferredColorScheme(.dark)

            if coordinator.isExtracting {
                ZStack {
                    Color.black.opacity(0.65).ignoresSafeArea()
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(KickTheme.kickGreen)
                            .scaleEffect(1.2)
                        Text(coordinator.extractStage)
                            .font(.subheadline.bold())
                            .foregroundColor(.white)
                        Button("İptal") {
                            coordinator.cancel()
                        }
                        .font(.caption.bold())
                        .foregroundColor(.white.opacity(0.8))
                        .padding(.top, 4)
                    }
                    .padding(22)
                    .background(KickTheme.panel, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(KickTheme.kickGreen.opacity(0.35), lineWidth: 1))
                }
            }
        }
        .fullScreenCover(item: $coordinator.activeStream, onDismiss: {
            OrientationManager.shared.lockPortrait()
            historyTick &+= 1
        }) { stream in
            KickCinemaPlayerView(
                stream: stream,
                onRetryExtract: { coordinator.retryLast() },
                onClose: { coordinator.activeStream = nil }
            )
            .preferredColorScheme(.dark)
        }
        .alert("Akış Hatası", isPresented: Binding(
            get: { coordinator.errorMessage != nil },
            set: { if !$0 { coordinator.errorMessage = nil } }
        )) {
            Button("Tekrar Dene") { coordinator.retryLast() }
            Button("Kapat", role: .cancel) {}
        } message: {
            Text(coordinator.errorMessage ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: .kickIzleForceShutdown)) { _ in
            coordinator.cancel()
        }
    }
}

// MARK: - Hype VOD Home

private struct KickHypeHomeView: View {
    @ObservedObject var coordinator: KickPlaybackCoordinator
    @Binding var historyTick: Int
    let onExit: () -> Void

    @State private var channel: KickChannelInfo?
    @State private var vods: [KickVODItem] = []
    @State private var resumeEntries: [KickWatchHistoryEntry] = []
    @State private var searchQuery = ""
    @State private var preferredQuality = KickWatchHistoryStore.shared.getPreferredQuality()
    @State private var syncCode = KickWatchHistoryStore.shared.getSyncCode()
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var showSyncSheet = false

    private var filteredVods: [KickVODItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return vods }
        return vods.filter {
            $0.title.lowercased().contains(q) || $0.category.lowercased().contains(q)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                channelHeaderCard

                // Controls row: Search + Quality + Sync status + Refresh
                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(KickTheme.muted)
                        TextField("Yayın veya kategori ara...", text: $searchQuery)
                            .textFieldStyle(.plain)
                            .foregroundColor(.white)
                        if !searchQuery.isEmpty {
                            Button { searchQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(KickTheme.muted)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(KickTheme.panel, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.08), lineWidth: 1))

                    HStack(spacing: 8) {
                        Menu {
                            ForEach(KickWatchHistoryStore.qualityOptions, id: \.value) { opt in
                                Button {
                                    preferredQuality = opt.value
                                    KickWatchHistoryStore.shared.setPreferredQuality(opt.value)
                                } label: {
                                    Label(opt.label, systemImage: preferredQuality == opt.value ? "checkmark" : "")
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "slider.horizontal.3")
                                Text(preferredQuality)
                                    .font(.caption.bold())
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(KickTheme.panel, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.1), lineWidth: 1))
                        }

                        Button { showSyncSheet = true } label: {
                            HStack(spacing: 5) {
                                Image(systemName: syncCode.count >= 4 ? "icloud.fill" : "icloud.slash")
                                Text(syncCode.count >= 4 ? "Bulut: Bağlı" : "Eşitleme: Kapalı")
                                    .font(.caption.bold())
                            }
                            .foregroundColor(syncCode.count >= 4 ? KickTheme.kickGreen : KickTheme.muted)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(KickTheme.panel, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(syncCode.count >= 4 ? KickTheme.kickGreen.opacity(0.45) : Color.white.opacity(0.1), lineWidth: 1)
                            )
                        }

                        Spacer()

                        Button { loadData() } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.subheadline.bold())
                                .foregroundColor(.white)
                                .padding(8)
                                .background(KickTheme.panel, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                // Kaldığın Yerden Devam Et
                if !resumeEntries.isEmpty && searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Kaldığın Yerden Devam Et")
                                .font(.headline.bold())
                                .foregroundColor(.white)
                            Spacer()
                            Text("\(resumeEntries.count) yayın")
                                .font(.caption)
                                .foregroundColor(KickTheme.muted)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(resumeEntries) { entry in
                                    let matched = vods.first(where: { $0.uuid == entry.uuid }) ?? KickVODItem(
                                        id: entry.uuid,
                                        uuid: entry.uuid,
                                        channelSlug: entry.channelSlug,
                                        title: entry.title,
                                        createdAt: entry.createdAt,
                                        durationSec: entry.duration,
                                        thumbnail: entry.thumbnail,
                                        category: entry.category,
                                        views: entry.views,
                                        source: ""
                                    )
                                    KickVODCardView(
                                        vod: matched,
                                        position: entry.position,
                                        showDelete: true,
                                        onPlay: { coordinator.launch(vod: matched) },
                                        onClearHistory: {
                                            KickWatchHistoryStore.shared.clearItem(watchKey: entry.uuid)
                                            refreshHistory()
                                        }
                                    )
                                    .frame(width: 265)
                                }
                            }
                        }
                    }
                }

                // Geçmiş Yayınlar
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Geçmiş Yayınlar")
                            .font(.headline.bold())
                            .foregroundColor(.white)
                        Spacer()
                        Text("\(filteredVods.count) yayın")
                            .font(.caption)
                            .foregroundColor(KickTheme.muted)
                    }

                    if isLoading && vods.isEmpty {
                        ProgressView("1/3 Kanal/API yükleniyor...")
                            .tint(KickTheme.kickGreen)
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                    } else if let err = loadError, vods.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.largeTitle)
                                .foregroundColor(.orange)
                            Text(err)
                                .font(.footnote)
                                .foregroundColor(.white.opacity(0.85))
                                .multilineTextAlignment(.center)
                            Button("Tekrar Dene") { loadData() }
                                .buttonStyle(.borderedProminent)
                                .tint(KickTheme.kickGreen)
                                .foregroundColor(.black)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                    } else if filteredVods.isEmpty {
                        Text("Eşleşen geçmiş yayın bulunamadı.")
                            .font(.subheadline)
                            .foregroundColor(KickTheme.muted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 30)
                    } else {
                        ForEach(filteredVods) { vod in
                            let pos = KickWatchHistoryStore.shared.entryFor(watchKey: vod.uuid)?.position ?? 0
                            KickVODCardView(
                                vod: vod,
                                position: pos,
                                showDelete: false,
                                onPlay: { coordinator.launch(vod: vod) },
                                onClearHistory: nil
                            )
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(KickTheme.bg.ignoresSafeArea())
        .navigationTitle("KickIzle")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: onExit) {
                    Label("SuperApp", systemImage: "square.grid.2x2")
                        .font(.caption.bold())
                        .foregroundColor(KickTheme.kickGreen)
                }
            }
        }
        .refreshable {
            loadData()
        }
        .sheet(isPresented: $showSyncSheet, onDismiss: {
            syncCode = KickWatchHistoryStore.shared.getSyncCode()
            refreshHistory()
        }) {
            KickSyncSheetView()
        }
        .onAppear {
            refreshHistory()
            if vods.isEmpty && !isLoading {
                loadData()
            }
        }
        .onChange(of: historyTick) { _ in
            refreshHistory()
        }
    }

    private var channelHeaderCard: some View {
        HStack(spacing: 12) {
            KickRemoteImage(urlString: channel?.profilePic ?? "")
                .frame(width: 48, height: 48)
                .clipShape(Circle())
                .overlay(Circle().stroke(KickTheme.kickGreen, lineWidth: 2))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(channel?.username ?? "Hype")
                        .font(.title3.bold())
                        .foregroundColor(.white)
                    Text("KICK VOD")
                        .font(.system(size: 10, weight: .black))
                        .foregroundColor(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(KickTheme.kickGreen, in: RoundedRectangle(cornerRadius: 5))
                }
                let fText = (channel?.followersCount ?? 0) > 0
                    ? "\(NumberFormatter.localizedString(from: NSNumber(value: channel?.followersCount ?? 0), number: .decimal)) takipçi • kick.com/hype/videos"
                    : "kick.com/hype/videos"
                Text(fText)
                    .font(.caption)
                    .foregroundColor(KickTheme.muted)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(12)
        .background(KickTheme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.08), lineWidth: 1))
    }

    private func refreshHistory() {
        resumeEntries = KickWatchHistoryStore.shared.getResumeEntries(limit: 6)
        preferredQuality = KickWatchHistoryStore.shared.getPreferredQuality()
        syncCode = KickWatchHistoryStore.shared.getSyncCode()
    }

    private func loadData() {
        isLoading = true
        loadError = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let info = try? KickService.shared.getChannelInfo(slug: kKickDefaultSlug)
            let channelID = info?.id ?? kKickDefaultChannelID
            do {
                let items = try KickService.shared.getChannelVideos(channelID: channelID, slug: kKickDefaultSlug)
                DispatchQueue.main.async {
                    self.channel = info ?? self.channel
                    self.vods = items
                    self.isLoading = false
                    self.refreshHistory()
                }
            } catch {
                DispatchQueue.main.async {
                    self.channel = info ?? self.channel
                    self.isLoading = false
                    self.loadError = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - VOD Card

private struct KickVODCardView: View {
    let vod: KickVODItem
    let position: Int
    let showDelete: Bool
    let onPlay: () -> Void
    let onClearHistory: (() -> Void)?

    private var progressRatio: Double {
        guard vod.durationSec > 0 else { return 0 }
        return min(1.0, max(0, Double(position) / Double(vod.durationSec)))
    }

    private var isCompleted: Bool {
        vod.durationSec > 60 && Double(position) >= Double(vod.durationSec) * 0.90
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                KickRemoteImage(urlString: vod.thumbnail)
                    .aspectRatio(16 / 9, contentMode: .fill)
                    .frame(maxWidth: .infinity)
                    .clipped()

                VStack {
                    HStack {
                        if isCompleted {
                            Text("İzlendi")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundColor(Color(red: 0.73, green: 0.97, blue: 0.82))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 6))
                        } else if position >= 10 {
                            Text("Kaldığın yer: \(kickFormatClock(Double(position)))")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundColor(KickTheme.warn)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 6))
                        }
                        Spacer()
                        if showDelete, let onDel = onClearHistory {
                            Button(action: onDel) {
                                Text("✕ Sil")
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundColor(Color(red: 0.99, green: 0.65, blue: 0.65))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Spacer()
                }
                .padding(8)

                Text(kickFormatDuration(vod.durationSec))
                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                    .foregroundColor(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 6))
                    .padding(8)

                if position >= 10 {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.white.opacity(0.18))
                            Rectangle().fill(KickTheme.kickGreen).frame(width: g.size.width * progressRatio)
                        }
                    }
                    .frame(height: 4)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(vod.title)
                    .font(.subheadline.bold())
                    .foregroundColor(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 6) {
                    if !vod.createdAt.isEmpty {
                        Text(kickFormatDate(vod.createdAt))
                    }
                    if vod.views > 0 {
                        Text("• \(kickFormatViews(vod.views)) izlenme")
                    }
                }
                .font(.caption)
                .foregroundColor(KickTheme.muted)
                .lineLimit(1)

                if !vod.category.isEmpty {
                    Text(vod.category)
                        .font(.caption2.bold())
                        .foregroundColor(.white.opacity(0.88))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .padding(11)
        }
        .background(KickTheme.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.08), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .onTapGesture(perform: onPlay)
    }
}

// MARK: - Cloud Sync Settings Sheet (Mac/Windows ntfy.sh Compatible)

private struct KickSyncSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var codeInput = KickWatchHistoryStore.shared.getSyncCode()
    @State private var statusMsg = ""
    @State private var isSyncing = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Bulut Eşitleme (Mac & Windows Uyumlu)") {
                    SecureField("Gizli oda kodu (en az 4 karakter)", text: $codeInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("Mac veya Windows KickIzle ile aynı gizli kodu girerseniz kaldığınız yayın dakikası otomatik eşlenir.")
                        .font(.caption)
                        .foregroundColor(KickTheme.muted)
                }

                Section {
                    Button {
                        let clean = KickWatchHistoryStore.shared.setSyncCode(codeInput)
                        codeInput = clean
                        statusMsg = clean.count >= 4 ? "Bulut odası bağlandı." : "Bulut eşitleme kapatıldı."
                    } label: {
                        Text("Kodu Kaydet")
                            .frame(maxWidth: .infinity)
                            .foregroundColor(.black)
                    }
                    .listRowBackground(KickTheme.kickGreen)

                    if codeInput.count >= 4 {
                        Button {
                            isSyncing = true
                            KickCloudSyncService.shared.syncNow { ok in
                                isSyncing = false
                                statusMsg = ok ? "Eşitleme tamamlandı." : "Yeni kayıt bulunamadı veya bağlanılamadı."
                            }
                        } label: {
                            HStack {
                                Text("Şimdi Eşitle")
                                Spacer()
                                if isSyncing { ProgressView().tint(KickTheme.kickGreen) }
                            }
                        }
                    }
                }

                if !statusMsg.isEmpty {
                    Section {
                        Text(statusMsg).font(.footnote).foregroundColor(KickTheme.kickGreen)
                    }
                }
            }
            .navigationTitle("Geçmiş Eşitleme")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Tamam") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

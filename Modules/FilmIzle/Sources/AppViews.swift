import SwiftUI

struct ActivePlayback: Identifiable {
    let id = UUID()
    let stream: MovieStreamResult
    let sourceURL: String?
    let meta: [String: Any]?
    let hasNext: Bool
    let onNext: (() -> Void)?
}

struct SourcePickerRequest: Identifiable {
    let id = UUID()
    let title: String
    let urls: [String]
    let meta: [String: Any]?
    let hasNext: Bool
    let onNext: (() -> Void)?
}

final class PlaybackCoordinator: ObservableObject {
    @Published var activePlayback: ActivePlayback?
    @Published var sourceRequest: SourcePickerRequest?
    @Published var isLoadingStream = false
    @Published var errorAlert: String?

    private var pendingLaunchAction: (() -> Void)?
    private var pendingFallbackWorkItem: DispatchWorkItem?
    private var recentProbedSessionIDs: Set<String> = []
    private var loadGeneration: UInt64 = 0

    func registerProbedSources(_ sources: [ProbedSource]) {
        recentProbedSessionIDs = Set(sources.compactMap { $0.streamResult?.sessionID })
    }

    func play(urls: [String], title: String, meta: [String: Any]?, hasNext: Bool = false, onNext: (() -> Void)? = nil) {
        let clean = urls.filter { !$0.isEmpty }
        guard !clean.isEmpty else { errorAlert = "Oynatılacak adres bulunamadı."; return }
        if clean.count > 1 {
            sourceRequest = SourcePickerRequest(title: title, urls: clean, meta: meta, hasNext: hasNext, onNext: onNext)
            return
        }
        launchSingle(url: clean[0], meta: meta, hasNext: hasNext, onNext: onNext)
    }

    /// Defers presenting `.fullScreenCover` until `.sheet` finishes dismissing so UIKit never drops or races the first cold-start presentation.
    func selectFromSourcePicker(_ probed: ProbedSource, meta: [String: Any]?, hasNext: Bool, onNext: (() -> Void)?) {
        pendingFallbackWorkItem?.cancel()
        pendingFallbackWorkItem = nil
        let action: () -> Void = { [weak self] in
            self?.launchPreProbed(probed, meta: meta, hasNext: hasNext, onNext: onNext)
        }
        if sourceRequest != nil {
            pendingLaunchAction = action
            sourceRequest = nil
            let fallback = DispatchWorkItem { [weak self] in
                self?.handleSourceSheetDismissed()
            }
            pendingFallbackWorkItem = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: fallback)
        } else {
            action()
        }
    }

    func handleSourceSheetDismissed() {
        pendingFallbackWorkItem?.cancel()
        pendingFallbackWorkItem = nil
        guard let action = pendingLaunchAction else { return }
        pendingLaunchAction = nil
        action()
    }

    func launchPreProbed(_ probed: ProbedSource, meta: [String: Any]?, hasNext: Bool, onNext: (() -> Void)?) {
        let proxy = LocalProxyServer.shared
        guard proxy.ensureRunning(), proxy.port > 0 else {
            errorAlert = "Yerel akış sunucusu başlatılamadı."
            return
        }
        if let res = probed.streamResult {
            let manifestURL = proxy.rootDir
                .appendingPathComponent(res.sessionID, isDirectory: true)
                .appendingPathComponent("master.m3u8")
            let sessionValid = (res.masterURL.port == Int(proxy.port))
                && FileManager.default.fileExists(atPath: manifestURL.path)
            if sessionValid {
                let finalRes = overrideWatchKeyIfNeeded(res, meta: meta)
                var keepIDs = recentProbedSessionIDs
                keepIDs.insert(finalRes.sessionID)
                proxy.cleanupOld(keepingSessionIDs: keepIDs)
                activePlayback = ActivePlayback(stream: finalRes, sourceURL: probed.url, meta: meta, hasNext: hasNext, onNext: onNext)
                return
            }
        }
        launchSingle(url: probed.url, meta: meta, hasNext: hasNext, onNext: onNext)
    }

    func launchSingle(url: String, meta: [String: Any]?, hasNext: Bool, onNext: (() -> Void)?) {
        guard LocalProxyServer.shared.ensureRunning(), LocalProxyServer.shared.port > 0 else {
            errorAlert = "Yerel akış sunucusu başlatılamadı."
            return
        }
        loadGeneration &+= 1
        let gen = loadGeneration
        isLoadingStream = true
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let extractor = StreamExtractor()
                let res = try extractor.extractMovie(pageURLString: url, proxy: LocalProxyServer.shared)
                let finalRes = self.overrideWatchKeyIfNeeded(res, meta: meta)
                DispatchQueue.main.async {
                    guard self.loadGeneration == gen else { return }
                    var keepIDs = self.recentProbedSessionIDs
                    keepIDs.insert(finalRes.sessionID)
                    LocalProxyServer.shared.cleanupOld(keepingSessionIDs: keepIDs)
                    self.isLoadingStream = false
                    self.activePlayback = ActivePlayback(stream: finalRes, sourceURL: url, meta: meta, hasNext: hasNext, onNext: onNext)
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.loadGeneration == gen else { return }
                    self.isLoadingStream = false
                    self.errorAlert = error.localizedDescription
                }
            }
        }
    }

    func resetState() {
        loadGeneration &+= 1
        pendingFallbackWorkItem?.cancel()
        pendingFallbackWorkItem = nil
        pendingLaunchAction = nil
        recentProbedSessionIDs.removeAll()
        activePlayback = nil
        sourceRequest = nil
        isLoadingStream = false
    }

    private func overrideWatchKeyIfNeeded(_ res: MovieStreamResult, meta: [String: Any]?) -> MovieStreamResult {
        let givenWK = (meta?["watch_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effectiveWK = givenWK.isEmpty ? res.watchKey : givenWK
        return MovieStreamResult(
            sessionID: res.sessionID, title: res.title, resolutionLabel: res.resolutionLabel,
            sourceLabel: res.sourceLabel, masterURL: res.masterURL, audioCount: res.audioCount,
            subtitleCount: res.subtitleCount, watchKey: effectiveWK,
            resumeSeconds: WatchHistoryStore.shared.getResumeSeconds(key: effectiveWK),
            comparedCount: res.comparedCount,
            declaredBitrateKbps: res.declaredBitrateKbps
        )
    }
}

struct RootTabView: View {
    var onExit: (() -> Void)? = nil
    @StateObject private var store = WatchHistoryStore.shared
    @StateObject private var config = RemoteConfigManager.shared
    @StateObject private var coordinator = PlaybackCoordinator()

    var body: some View {
        ZStack {
            TabView {
                ExploreView(onExit: onExit)
                    .tabItem { Label("Keşfet", systemImage: "film") }
                FavoritesView()
                    .tabItem { Label("Favoriler", systemImage: "star.fill") }
                HistoryView()
                    .tabItem { Label("Geçmiş", systemImage: "clock.fill") }
                SettingsView()
                    .tabItem { Label("Ayarlar", systemImage: "gearshape.fill") }
            }
            .tint(.pink)
            .environmentObject(store)
            .environmentObject(config)
            .environmentObject(coordinator)

            if coordinator.isLoadingStream {
                Color.black.opacity(0.55).ignoresSafeArea()
                VStack(spacing: 8) {
                    ProgressView("Yükleniyor...")
                        .tint(.white)
                        .foregroundColor(.white)
                    Text("1/3 Kaynak • Akış hazırlanıyor")
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.white.opacity(0.75))
                }
                .padding(20)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .fullScreenCover(item: $coordinator.activePlayback) { pb in
            CinemaPlayerView(
                stream: pb.stream,
                meta: pb.meta,
                hasNextEpisode: pb.hasNext,
                onNextEpisode: pb.onNext,
                onRetryExtract: pb.sourceURL.map { retryURL in
                    {
                        coordinator.activePlayback = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            coordinator.launchSingle(url: retryURL, meta: pb.meta, hasNext: pb.hasNext, onNext: pb.onNext)
                        }
                    }
                },
                onClose: { coordinator.activePlayback = nil }
            )
        }
        .sheet(item: $coordinator.sourceRequest, onDismiss: {
            coordinator.handleSourceSheetDismissed()
        }) { req in
            SourcePickerSheet(
                request: req,
                onProbed: { coordinator.registerProbedSources($0) },
                onPick: { picked in
                    coordinator.selectFromSourcePicker(picked, meta: req.meta, hasNext: req.hasNext, onNext: req.onNext)
                }
            )
        }
        .alert("Hata", isPresented: Binding(
            get: { coordinator.errorAlert != nil },
            set: { if !$0 { coordinator.errorAlert = nil } }
        )) {
            Button("Tamam", role: .cancel) {}
        } message: {
            Text(coordinator.errorAlert ?? "")
        }
        .alert(item: $config.availableUpdate) { upd in
            Alert(
                title: Text("Yeni Sürüm Mevcut (v\(upd.latestVersion))"),
                message: Text(upd.releaseNotes),
                primaryButton: .default(Text("İndir")) {
                    if let u = upd.downloadURL { UIApplication.shared.open(u) }
                },
                secondaryButton: .cancel(Text("Sonra"))
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .filmIzleForceShutdown)) { _ in
            coordinator.resetState()
        }
    }
}

struct ExploreView: View {
    var onExit: (() -> Void)? = nil
    @EnvironmentObject var store: WatchHistoryStore
    @EnvironmentObject var coordinator: PlaybackCoordinator

    @State private var query = ""
    @State private var items: [CatalogItem] = []
    @State private var isLoading = false
    @State private var heading = "Öne Çıkanlar"
    @State private var selectedSeries: CatalogItem?

    private let columns = [GridItem(.adaptive(minimum: 112), spacing: 12)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if query.isEmpty && !store.continueWatching.isEmpty {
                        Text("Kaldığın Yerden Devam Et")
                            .font(.headline)
                            .padding(.horizontal)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(store.continueWatching.prefix(10)) { entry in
                                    ContinueCard(entry: entry) {
                                        let meta: [String: Any] = [
                                            "title": entry.title, "url": entry.url, "urls": entry.urls,
                                            "kind": entry.kind, "poster": entry.poster, "watch_key": entry.id
                                        ]
                                        coordinator.play(urls: entry.urls, title: entry.title, meta: meta)
                                    } onDismiss: {
                                        store.dismissProgress(key: entry.id)
                                    }
                                }
                            }
                            .padding(.horizontal)
                        }
                    }

                    HStack {
                        Text(heading).font(.headline)
                        Spacer()
                        if isLoading { ProgressView().scaleEffect(0.85) }
                    }
                    .padding(.horizontal)

                    if items.isEmpty && !isLoading {
                        Text("Sonuç bulunamadı.")
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 40)
                    } else {
                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(items) { item in
                                CatalogCardView(item: item) {
                                    handleTap(item)
                                }
                            }
                        }
                        .padding(.horizontal)
                    }
                }
                .padding(.vertical, 10)
            }
            .navigationTitle("FilmIzle")
            .toolbar {
                if let onExit = onExit {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: onExit) {
                            HStack(spacing: 4) {
                                Image(systemName: "square.grid.2x2.fill")
                                Text("SuperApp")
                            }
                            .font(.subheadline.weight(.semibold))
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Dizi veya film ara...")
            .onSubmit(of: .search) { runSearch() }
            .onChange(of: query) { newVal in
                if newVal.trimmingCharacters(in: .whitespaces).isEmpty && heading != "Öne Çıkanlar" {
                    loadHome()
                }
            }
            .refreshable { loadHome() }
            .navigationDestination(item: $selectedSeries) { seriesItem in
                SeriesDetailView(item: seriesItem)
            }
            .onAppear {
                if items.isEmpty { loadHome() }
            }
        }
    }

    private func handleTap(_ item: CatalogItem) {
        if item.kind == "dizi" {
            selectedSeries = item
        } else {
            coordinator.play(urls: item.urls, title: item.title, meta: item.toDict())
        }
    }

    private func loadHome() {
        isLoading = true
        heading = "Öne Çıkanlar"
        DispatchQueue.global(qos: .userInitiated).async {
            let res = CatalogService.shared.getHomeCatalog()
            DispatchQueue.main.async {
                self.items = res
                self.isLoading = false
            }
        }
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { loadHome(); return }
        isLoading = true
        heading = "\"\(q)\" Sonuçları"
        DispatchQueue.global(qos: .userInitiated).async {
            let res = CatalogService.shared.searchCatalog(query: q)
            DispatchQueue.main.async {
                self.items = res
                self.isLoading = false
            }
        }
    }
}

struct ContinueCard: View {
    let entry: WatchEntry
    let onPlay: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: onPlay) {
                HStack(spacing: 10) {
                    AsyncImage(url: URL(string: entry.poster)) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
                        Color.gray.opacity(0.25)
                    }
                    .frame(width: 48, height: 68)
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .lineLimit(2)
                        Text("⏸ \(formatDuration(Double(entry.position)))'de kaldı")
                            .font(.caption)
                            .foregroundColor(.yellow)
                    }
                    .frame(width: 140, alignment: .leading)
                }
                .padding(8)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.yellow.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)

            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(5)
            }
        }
    }
}

struct CatalogCardView: View {
    @EnvironmentObject var store: WatchHistoryStore
    let item: CatalogItem
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topLeading) {
                    AsyncImage(url: URL(string: item.poster)) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
                        ZStack {
                            Color(.secondarySystemBackground)
                            Image(systemName: "film").foregroundColor(.secondary)
                        }
                    }
                    .frame(height: 165)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                    HStack {
                        Text(item.kind == "dizi" ? "DİZİ" : "FİLM")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(item.kind == "dizi" ? Color.pink : Color.black.opacity(0.75))
                            .foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        Spacer()
                        Button {
                            store.toggleFavorite(item: item)
                        } label: {
                            Image(systemName: store.isFavorite(title: item.title) ? "star.fill" : "star")
                                .font(.caption)
                                .foregroundColor(store.isFavorite(title: item.title) ? .yellow : .white)
                                .padding(5)
                                .background(Color.black.opacity(0.6), in: Circle())
                        }
                    }
                    .padding(6)
                }

                Text(item.title)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(2)

                if !item.meta.isEmpty {
                    Text(item.meta)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                if let st = store.statusFor(watchKey: item.watchKey) {
                    if st.status == "completed" {
                        Text("✓ İzlendi").font(.caption2.bold()).foregroundColor(.green)
                    } else if st.status == "in_progress" && st.position >= 10 {
                        Text("⏸ \(formatDuration(Double(st.position)))").font(.caption2.bold()).foregroundColor(.yellow)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }
}

struct SeriesDetailView: View {
    @EnvironmentObject var store: WatchHistoryStore
    @EnvironmentObject var coordinator: PlaybackCoordinator
    let item: CatalogItem

    @State private var detail: SeriesDetail?
    @State private var selectedSeason: Int = 1
    @State private var isLoading = true
    @State private var errorText: String?

    var body: some View {
        ScrollView {
            if isLoading {
                ProgressView("Bölümler yükleniyor...").padding(.top, 60)
            } else if let err = errorText {
                Text(err).foregroundColor(.red).padding()
            } else if let d = detail {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top, spacing: 14) {
                        AsyncImage(url: URL(string: d.poster.isEmpty ? item.poster : d.poster)) { img in
                            img.resizable().scaledToFill()
                        } placeholder: {
                            Color(.secondarySystemBackground)
                        }
                        .frame(width: 96, height: 140)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                        VStack(alignment: .leading, spacing: 8) {
                            Text(d.title).font(.title3.bold())
                            Text("\(d.sortedSeasonNumbers.count) Sezon").font(.subheadline).foregroundColor(.secondary)
                            Button {
                                store.toggleFavorite(item: item)
                            } label: {
                                Label(store.isFavorite(title: item.title) ? "Favorilerde" : "Favorilere Ekle",
                                      systemImage: store.isFavorite(title: item.title) ? "star.fill" : "star")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.bordered)
                            .tint(.yellow)
                        }
                    }
                    .padding(.horizontal)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(d.sortedSeasonNumbers, id: \.self) { sn in
                                Button("\(sn). Sezon") { selectedSeason = sn }
                                    .buttonStyle(.borderedProminent)
                                    .tint(selectedSeason == sn ? .pink : Color(.secondarySystemBackground))
                                    .foregroundColor(.white)
                            }
                        }
                        .padding(.horizontal)
                    }

                    let eps = d.seasons[selectedSeason] ?? []
                    LazyVStack(spacing: 10) {
                        ForEach(Array(eps.enumerated()), id: \.element.id) { idx, ep in
                            let st = store.statusFor(watchKey: ep.watchKey)
                            Button {
                                playEpisode(detail: d, eps: eps, index: idx)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(ep.title).font(.subheadline.weight(.medium)).foregroundColor(.primary)
                                        HStack(spacing: 8) {
                                            if let st = st, st.status == "completed" {
                                                Text("✓ İzlendi").foregroundColor(.green)
                                            } else if let st = st, st.status == "in_progress", st.position >= 10 {
                                                Text("⏸ \(formatDuration(Double(st.position)))'de kaldı").foregroundColor(.yellow)
                                            }
                                            if !ep.date.isEmpty {
                                                Text(ep.date).foregroundColor(.secondary)
                                            }
                                            if ep.urls.count > 1 {
                                                Text("• \(ep.urls.count) kaynak").foregroundColor(.pink)
                                            }
                                        }
                                        .font(.caption2)
                                    }
                                    Spacer()
                                    Image(systemName: "play.circle.fill").font(.title3).foregroundColor(.pink)
                                }
                                .padding(12)
                                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
                .padding(.vertical)
            }
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { loadSeries() }
    }

    private func loadSeries() {
        isLoading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let res = CatalogService.shared.getSeriesEpisodes(urls: item.urls)
            DispatchQueue.main.async {
                self.isLoading = false
                if let r = res {
                    self.detail = r
                    self.selectedSeason = r.sortedSeasonNumbers.first ?? 1
                } else {
                    self.errorText = "Bölümler alınamadı."
                }
            }
        }
    }

    private func playEpisode(detail: SeriesDetail, eps: [EpisodeItem], index: Int) {
        let ep = eps[index]
        let epTitle = "\(detail.title) - \(ep.season). Sezon \(ep.title)"
        let meta: [String: Any] = [
            "title": epTitle, "url": ep.url, "urls": ep.urls,
            "kind": "dizi", "poster": detail.poster.isEmpty ? item.poster : detail.poster,
            "watch_key": ep.watchKey
        ]
        let hasNext = index + 1 < eps.count
        let onNext: (() -> Void)? = hasNext ? {
            playEpisode(detail: detail, eps: eps, index: index + 1)
        } : nil
        coordinator.play(urls: ep.urls, title: epTitle, meta: meta, hasNext: hasNext, onNext: onNext)
    }
}

struct SourcePickerSheet: View {
    let request: SourcePickerRequest
    var onProbed: (([ProbedSource]) -> Void)? = nil
    let onPick: (ProbedSource) -> Void

    @State private var sources: [ProbedSource] = []
    @State private var isProbing = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if isProbing {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("\(request.urls.count) kaynakta kalite ve hız ölçülüyor...")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                } else {
                    List(Array(sources.enumerated()), id: \.element.id) { idx, s in
                        Button {
                            onPick(s)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(s.source).font(.headline)
                                        if idx == 0 && s.healthy {
                                            Text("★ En Kaliteli")
                                                .font(.caption2.bold())
                                                .foregroundColor(.green)
                                        }
                                    }
                                    if s.healthy {
                                        let mbps = s.bitrateKbps > 0 ? " • \(String(format: "%.1f", Double(s.bitrateKbps) / 1000.0)) Mbps" : ""
                                        let sub = s.subtitles > 0 ? " • \(s.subtitles) altyazı" : ""
                                        Text("\(s.resolution)\(mbps)\(sub)")
                                            .font(.caption).foregroundColor(.secondary)
                                    } else {
                                        Text(s.error.isEmpty ? "Erişilemiyor" : s.error)
                                            .font(.caption).foregroundColor(.red)
                                    }
                                }
                                Spacer()
                                Image(systemName: "play.fill").foregroundColor(s.healthy ? .pink : .gray)
                            }
                        }
                        .disabled(!s.healthy)
                    }
                }
            }
            .navigationTitle("Kaynak Seç")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Kapat") { dismiss() }
                }
            }
            .onAppear {
                _ = LocalProxyServer.shared.ensureRunning()
                DispatchQueue.global(qos: .userInitiated).async {
                    let list = StreamExtractor().listStreamSources(urls: request.urls, proxy: LocalProxyServer.shared)
                    DispatchQueue.main.async {
                        self.onProbed?(list)
                        self.sources = list
                        self.isProbing = false
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct FavoritesView: View {
    @EnvironmentObject var store: WatchHistoryStore
    @EnvironmentObject var coordinator: PlaybackCoordinator
    @State private var selectedSeries: CatalogItem?
    private let columns = [GridItem(.adaptive(minimum: 112), spacing: 12)]

    var body: some View {
        NavigationStack {
            ScrollView {
                if store.favorites.isEmpty {
                    Text("Henüz favori eklemedin.")
                        .foregroundColor(.secondary)
                        .padding(.top, 60)
                } else {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(store.favorites) { item in
                            CatalogCardView(item: item) {
                                if item.kind == "dizi" { selectedSeries = item }
                                else { coordinator.play(urls: item.urls, title: item.title, meta: item.toDict()) }
                            }
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle("Favoriler")
            .navigationDestination(item: $selectedSeries) { SeriesDetailView(item: $0) }
        }
    }
}

struct HistoryView: View {
    @EnvironmentObject var store: WatchHistoryStore
    @EnvironmentObject var coordinator: PlaybackCoordinator

    var body: some View {
        NavigationStack {
            List {
                if store.allWatchEntries.isEmpty {
                    Text("İzleme geçmişi boş.").foregroundColor(.secondary)
                } else {
                    ForEach(store.allWatchEntries) { entry in
                        Button {
                            let meta: [String: Any] = [
                                "title": entry.title, "url": entry.url, "urls": entry.urls,
                                "kind": entry.kind, "poster": entry.poster, "watch_key": entry.id
                            ]
                            coordinator.play(urls: entry.urls, title: entry.title, meta: meta)
                        } label: {
                            HStack(spacing: 12) {
                                AsyncImage(url: URL(string: entry.poster)) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: {
                                    Color(.secondarySystemBackground)
                                }
                                .frame(width: 44, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 6))

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                                    if entry.status == "completed" {
                                        Text("✓ İzlendi").font(.caption).foregroundColor(.green)
                                    } else {
                                        Text("⏸ \(formatDuration(Double(entry.position))) / \(formatDuration(Double(entry.duration)))")
                                            .font(.caption).foregroundColor(.yellow)
                                    }
                                }
                                Spacer()
                                Image(systemName: "play.circle").foregroundColor(.pink)
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                store.dismissProgress(key: entry.id)
                            } label: { Label("Kaldır", systemImage: "trash") }
                        }
                    }
                }
            }
            .navigationTitle("Geçmiş")
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var config: RemoteConfigManager
    @EnvironmentObject var store: WatchHistoryStore

    @State private var configURL = RemoteConfigManager.shared.configURLString
    @State private var syncKey = WatchHistoryStore.shared.getSyncKey()
    @State private var syncMessage = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Harici Site Adresleri & Güncelleme (JSON)") {
                    TextField("https://raw.githubusercontent.com/.../sites.json", text: $configURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote)
                    Button {
                        config.configURLString = configURL
                        config.refreshFromRemote()
                    } label: {
                        HStack {
                            Text("Adresleri ve Sürümü Kontrol Et")
                            Spacer()
                            if config.isRefreshing { ProgressView() }
                        }
                    }
                    if !config.lastRefreshMessage.isEmpty {
                        Text(config.lastRefreshMessage).font(.caption).foregroundColor(.secondary)
                    }
                    LabeledContent("Mevcut Sürüm", value: "v\(config.currentAppVersion)")
                }

                Section("Aktif Site Adresleri") {
                    LabeledContent("HDFilmKedisi", value: config.sites.hdfilmkedisi)
                    LabeledContent("DDiziBOX", value: config.sites.ddizibox)
                    LabeledContent("DiziBOX", value: config.sites.dizibox)
                    LabeledContent("Dizi.life", value: config.sites.dizilife)
                    LabeledContent("DiziPAL", value: config.sites.dizipal)
                    LabeledContent("DiziPAL Orj", value: config.sites.dizipalorj)
                }
                .font(.caption)

                Section("Mac / Windows Eşitleme (Sync)") {
                    TextField("Gizli sync kodu (örn. benim-sinema-2026)", text: $syncKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Kaydet ve Eşitle") {
                        let clean = store.setSyncKey(syncKey)
                        guard !clean.isEmpty else { syncMessage = "Sync kodu boş olamaz."; return }
                        syncMessage = "Eşitleniyor..."
                        DispatchQueue.global(qos: .userInitiated).async {
                            let res = store.syncPullAndMerge()
                            store.syncPushAsync(force: true)
                            DispatchQueue.main.async { syncMessage = res.1 }
                        }
                    }
                    if !syncMessage.isEmpty {
                        Text(syncMessage).font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("Ayarlar")
        }
    }
}

import SwiftUI
import AVFoundation
import UIKit

final class PlayerContainerUIView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct VideoLayerView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerContainerUIView {
        let v = PlayerContainerUIView()
        v.backgroundColor = .black
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.player = player
        return v
    }
    func updateUIView(_ uiView: PlayerContainerUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }
}

final class PlayerViewModel: ObservableObject {
    let player = AVPlayer()

    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isBuffering = true
    @Published var loadingStageText = "1/3 Kaynak doğrulanıyor"
    @Published var errorMessage: String?
    @Published var audioOptions: [AVMediaSelectionOption] = []
    @Published var selectedAudioIndex: Int = 0
    @Published var subtitleOptions: [AVMediaSelectionOption] = []
    @Published var selectedSubtitleIndex: Int = -1 // -1 = Off
    @Published var showNextEpisodeButton = false

    var isSeeking = false
    private var timeObserver: Any?
    private var statusObs: NSKeyValueObservation?
    private var keepUpObs: NSKeyValueObservation?
    private var timeControlObs: NSKeyValueObservation?
    private var stallObs: NSObjectProtocol?
    private var failedToEndObs: NSObjectProtocol?
    private var errorLogObs: NSObjectProtocol?
    private var loadTimeoutWorkItem: DispatchWorkItem?
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var currentStream: MovieStreamResult?
    private var currentWatchKey = ""
    private var currentMeta: [String: Any]?
    private var pendingResume = 0
    private var isApplyingResume = false
    private var hasStartedPlayingOnce = false
    private var lastObservedTime: Double = 0
    private var lastSavedTick = 0
    private var hasNextEpisode = false

    deinit {
        removeLifecycleObservers()
    }

    private func technicalErrorDetail(item: AVPlayerItem?, fallback: String) -> String {
        var parts: [String] = []
        if let src = currentStream?.sourceLabel, !src.isEmpty {
            parts.append("Kaynak: \(src)")
        }
        if let err = item?.error as NSError? {
            parts.append("\(err.localizedDescription) (kod \(err.code))")
        } else if let pErr = player.error as NSError? {
            parts.append("\(pErr.localizedDescription) (kod \(pErr.code))")
        }
        if let ev = item?.errorLog()?.events.last {
            let status = ev.errorStatusCode
            let comment = ev.errorComment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if status != 0 {
                parts.append(comment.isEmpty ? "HTTP/Akış \(status)" : "HTTP/Akış \(status): \(comment)")
            } else if !comment.isEmpty {
                parts.append(comment)
            }
        }
        return parts.count <= (currentStream == nil ? 0 : 1) ? fallback : parts.joined(separator: " • ")
    }

    func load(stream: MovieStreamResult, meta: [String: Any]?, hasNext: Bool, timeoutSeconds: TimeInterval = 15) {
        stop(deactivateAudioSession: false)
        loadingStageText = "1/3 Kaynak doğrulanıyor"
        errorMessage = nil
        isBuffering = true
        hasStartedPlayingOnce = false
        lastObservedTime = 0
        audioOptions = []
        subtitleOptions = []
        selectedSubtitleIndex = -1

        loadingStageText = "2/3 Proxy hazırlanıyor"
        guard LocalProxyServer.shared.ensureRunning(), LocalProxyServer.shared.port > 0 else {
            isBuffering = false
            errorMessage = "2/3 Proxy başlatılamadı (port alınamadı)."
            return
        }

        if stream.masterURL.host == "127.0.0.1" {
            let expectedPort = Int(LocalProxyServer.shared.port)
            let manifestPath = LocalProxyServer.shared.rootDir
                .appendingPathComponent(stream.sessionID, isDirectory: true)
                .appendingPathComponent("master.m3u8")
            if stream.masterURL.port != expectedPort || !FileManager.default.fileExists(atPath: manifestPath.path) {
                isBuffering = false
                errorMessage = "2/3 Proxy oturumu yenilenmeli (port/manifest uyumsuz). Tekrar dene."
                return
            }
        }

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
        UIApplication.shared.isIdleTimerDisabled = true

        currentStream = stream
        currentWatchKey = stream.watchKey
        currentMeta = meta
        let freshResume = WatchHistoryStore.shared.getResumeSeconds(key: stream.watchKey)
        pendingResume = max(stream.resumeSeconds, freshResume)
        isApplyingResume = pendingResume > 0
        hasNextEpisode = hasNext
        lastSavedTick = pendingResume
        errorMessage = nil
        isBuffering = true
        loadingStageText = "3/3 Oynatıcı bağlanıyor"
        showNextEpisodeButton = false

        installLifecycleObservers()

        let asset = AVURLAsset(url: stream.masterURL)
        let item = AVPlayerItem(asset: asset)
        item.preferredPeakBitRate = 0
        item.preferredForwardBufferDuration = 4
        player.automaticallyWaitsToMinimizeStalling = true
        player.replaceCurrentItem(with: item)

        scheduleLoadTimeout(for: item, seconds: timeoutSeconds)

        statusObs = item.observe(\.status, options: [.new, .initial]) { [weak self] obs, _ in
            DispatchQueue.main.async {
                guard let self = self, self.player.currentItem === obs else { return }
                switch obs.status {
                case .readyToPlay:
                    self.loadingStageText = "3/3 Oynatıcı hazır"
                    self.populateTracksAsync(asset: asset, item: obs)
                    let dur = CMTimeGetSeconds(obs.duration)
                    if dur.isFinite && dur > 0 { self.duration = dur }
                    if self.pendingResume > 0 {
                        let sec = Double(self.pendingResume)
                        self.pendingResume = 0
                        self.currentTime = sec
                        self.player.seek(
                            to: CMTime(seconds: sec, preferredTimescale: 600),
                            toleranceBefore: CMTime(seconds: 1, preferredTimescale: 600),
                            toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600)
                        ) { [weak self] _ in
                            DispatchQueue.main.async {
                                guard let self = self, self.player.currentItem === obs else { return }
                                self.isApplyingResume = false
                                self.lastSavedTick = Int(sec)
                                self.player.play()
                                self.isPlaying = true
                            }
                        }
                    } else {
                        self.isApplyingResume = false
                        if self.player.timeControlStatus == .playing {
                            self.hasStartedPlayingOnce = true
                            self.cancelLoadTimeout()
                            self.isBuffering = false
                        } else if self.player.rate == 0 {
                            self.player.play()
                            self.isPlaying = true
                        }
                    }
                case .failed:
                    self.cancelLoadTimeout()
                    self.isBuffering = false
                    self.isApplyingResume = false
                    self.errorMessage = self.technicalErrorDetail(item: obs, fallback: "3/3 Oynatıcı akışı başlatamadı.")
                default:
                    break
                }
            }
        }

        keepUpObs = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new, .initial]) { [weak self] obs, _ in
            DispatchQueue.main.async {
                guard let self = self, self.player.currentItem === obs else { return }
                if obs.status == .readyToPlay && obs.isPlaybackLikelyToKeepUp && !self.isApplyingResume && self.errorMessage == nil {
                    if self.player.rate == 0 {
                        self.player.play()
                        self.isPlaying = true
                    }
                    if self.player.timeControlStatus == .playing {
                        self.hasStartedPlayingOnce = true
                        self.cancelLoadTimeout()
                        self.isBuffering = false
                    }
                }
            }
        }

        timeControlObs = player.observe(\.timeControlStatus, options: [.initial, .new, .old]) { [weak self] p, change in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let playingNow = (p.timeControlStatus == .playing)
                self.isPlaying = playingNow
                if playingNow {
                    self.hasStartedPlayingOnce = true
                    self.cancelLoadTimeout()
                    self.isBuffering = false
                } else if p.timeControlStatus == .waitingToPlayAtSpecifiedRate && self.errorMessage == nil {
                    self.isBuffering = true
                    self.loadingStageText = "3/3 Oynatıcı tamponluyor"
                    if let curItem = p.currentItem, (self.hasStartedPlayingOnce || self.loadTimeoutWorkItem == nil) {
                        self.scheduleLoadTimeout(for: curItem, seconds: timeoutSeconds)
                    }
                }
                if let pErr = p.error {
                    self.cancelLoadTimeout()
                    self.isBuffering = false
                    self.errorMessage = self.technicalErrorDetail(item: p.currentItem, fallback: pErr.localizedDescription)
                }
                if change.oldValue == .playing && p.timeControlStatus == .paused {
                    self.saveProgressNow(forceSync: true)
                }
            }
        }

        failedToEndObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            guard let self = self else { return }
            self.cancelLoadTimeout()
            self.isBuffering = false
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            self.errorMessage = self.technicalErrorDetail(item: item, fallback: err?.localizedDescription ?? "Video akışı kesildi.")
        }

        errorLogObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemNewErrorLogEntry, object: item, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            if item.status == .failed && self.errorMessage == nil {
                self.cancelLoadTimeout()
                self.isBuffering = false
                self.errorMessage = self.technicalErrorDetail(item: item, fallback: "Akış segmenti okunamadı.")
            }
        }

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            guard let self = self, !self.isSeeking, !self.isApplyingResume, let item = self.player.currentItem else { return }
            let cur = CMTimeGetSeconds(time)
            let dur = CMTimeGetSeconds(item.duration)
            let timeAdvanced = cur.isFinite && cur > 0.05 && cur > (self.lastObservedTime + 0.02)
            let playingNow = (self.player.rate > 0 && self.player.timeControlStatus == .playing) || (self.player.rate > 0 && timeAdvanced)
            self.isPlaying = playingNow
            if playingNow {
                self.hasStartedPlayingOnce = true
                if self.isBuffering {
                    self.cancelLoadTimeout()
                    self.isBuffering = false
                }
            }
            if cur.isFinite {
                self.lastObservedTime = max(0, cur)
                self.currentTime = max(0, cur)
            }
            let durInt = (dur.isFinite && dur > 0) ? Int(dur) : 0
            if dur.isFinite && dur > 0 {
                self.duration = dur
                if self.hasNextEpisode && (dur - cur) <= 45 {
                    self.showNextEpisodeButton = true
                }
            }
            if cur.isFinite {
                let curInt = Int(cur)
                if curInt >= 3 && abs(curInt - self.lastSavedTick) >= 5 && !self.currentWatchKey.isEmpty {
                    self.lastSavedTick = curInt
                    WatchHistoryStore.shared.saveProgress(key: self.currentWatchKey, position: curInt, duration: durInt, meta: self.currentMeta)
                }
            }
        }

        stallObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.player.play() }
        }
        if !isApplyingResume {
            player.play()
            isPlaying = true
        }
    }

    private func installLifecycleObservers() {
        removeLifecycleObservers()
        let names: [Notification.Name] = [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willTerminateNotification
        ]
        lifecycleObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.saveProgressNow(forceSync: true)
            }
        }
        let shutdownObs = NotificationCenter.default.addObserver(forName: .filmIzleForceShutdown, object: nil, queue: .main) { [weak self] _ in
            self?.stop()
        }
        lifecycleObservers.append(shutdownObs)
    }

    private func removeLifecycleObservers() {
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        lifecycleObservers.removeAll()
    }

    func saveProgressNow(forceSync: Bool) {
        guard !currentWatchKey.isEmpty, !isApplyingResume else { return }
        let rawCur = CMTimeGetSeconds(player.currentTime())
        let cur = (rawCur.isFinite && rawCur >= 0) ? rawCur : currentTime
        let rawDur = player.currentItem.map { CMTimeGetSeconds($0.duration) } ?? duration
        let durInt = (rawDur.isFinite && rawDur > 0) ? Int(rawDur) : (duration > 0 ? Int(duration) : 0)
        let curInt = Int(cur)
        guard curInt >= 3 else { return }
        lastSavedTick = curInt
        WatchHistoryStore.shared.saveProgress(key: currentWatchKey, position: curInt, duration: durInt, meta: currentMeta)
        if forceSync {
            WatchHistoryStore.shared.syncPushAsync(force: true)
        }
    }

    private func populateTracksAsync(asset: AVURLAsset, item: AVPlayerItem) {
        Task { [weak self] in
            let audioGroup = try? await asset.loadMediaSelectionGroup(for: .audible)
            let subGroup = try? await asset.loadMediaSelectionGroup(for: .legible)
            await MainActor.run {
                guard let self = self, self.player.currentItem === item else { return }
                if let audioGroup = audioGroup, audioGroup.options.count > 1 {
                    self.audioOptions = audioGroup.options
                    var defIdx = 0
                    for (i, opt) in self.audioOptions.enumerated() {
                        if opt.displayName.lowercased().contains("türk") || opt.extendedLanguageTag?.lowercased().hasPrefix("tr") == true {
                            defIdx = i; break
                        }
                    }
                    self.selectedAudioIndex = defIdx
                    if item.currentMediaSelection.selectedMediaOption(in: audioGroup) != self.audioOptions[defIdx] {
                        item.select(self.audioOptions[defIdx], in: audioGroup)
                    }
                } else {
                    self.audioOptions = []
                }

                if let subGroup = subGroup, !subGroup.options.isEmpty {
                    self.subtitleOptions = subGroup.options
                    self.selectedSubtitleIndex = -1
                    if item.currentMediaSelection.selectedMediaOption(in: subGroup) != nil {
                        item.select(nil, in: subGroup)
                    }
                } else {
                    self.subtitleOptions = []
                }
            }
        }
    }

    func selectAudio(index: Int) {
        guard index >= 0 && index < audioOptions.count,
              let item = player.currentItem,
              let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .audible) else { return }
        selectedAudioIndex = index
        item.select(audioOptions[index], in: group)
    }

    func selectSubtitle(index: Int) {
        guard let item = player.currentItem,
              let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .legible) else { return }
        selectedSubtitleIndex = index
        if index < 0 || index >= subtitleOptions.count {
            item.select(nil, in: group)
        } else {
            item.select(subtitleOptions[index], in: group)
        }
    }

    func togglePlayPause() {
        if player.rate > 0 {
            player.pause()
            isPlaying = false
            UIApplication.shared.isIdleTimerDisabled = false
            saveProgressNow(forceSync: true)
        } else {
            player.play()
            isPlaying = true
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, duration > 0 ? duration : seconds))
        currentTime = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                self?.saveProgressNow(forceSync: false)
            }
        }
    }

    func skip(by delta: Double) {
        seek(to: currentTime + delta)
    }

    private func cancelLoadTimeout() {
        loadTimeoutWorkItem?.cancel()
        loadTimeoutWorkItem = nil
    }

    private func scheduleLoadTimeout(for item: AVPlayerItem, seconds: TimeInterval = 15) {
        cancelLoadTimeout()
        let secsInt = Int(round(seconds))
        let work = DispatchWorkItem { [weak self, weak item] in
            guard let self = self, let item = item, self.player.currentItem === item else { return }
            let notPlayingYet = (item.status != .readyToPlay) || (!self.hasStartedPlayingOnce && self.player.timeControlStatus != .playing)
            if notPlayingYet && self.errorMessage == nil {
                self.isBuffering = false
                self.isApplyingResume = false
                self.errorMessage = self.technicalErrorDetail(
                    item: item,
                    fallback: "\(secsInt) sn zaman aşımı (\(self.loadingStageText)). Kaynak veya akış yanıt vermedi."
                )
            }
        }
        loadTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func retryCurrentStream() -> Bool {
        guard let stream = currentStream else { return false }
        if stream.masterURL.host == "127.0.0.1" {
            let expectedPort = Int(LocalProxyServer.shared.port)
            let manifestPath = LocalProxyServer.shared.rootDir
                .appendingPathComponent(stream.sessionID, isDirectory: true)
                .appendingPathComponent("master.m3u8")
            if !LocalProxyServer.shared.isRunning || stream.masterURL.port != expectedPort || !FileManager.default.fileExists(atPath: manifestPath.path) {
                return false
            }
        }
        load(stream: stream, meta: currentMeta, hasNext: hasNextEpisode)
        return true
    }

    func stop(deactivateAudioSession: Bool = true) {
        saveProgressNow(forceSync: true)
        removeLifecycleObservers()
        cancelLoadTimeout()
        UIApplication.shared.isIdleTimerDisabled = false
        statusObs?.invalidate(); statusObs = nil
        keepUpObs?.invalidate(); keepUpObs = nil
        timeControlObs?.invalidate(); timeControlObs = nil
        if let obs = timeObserver { player.removeTimeObserver(obs); timeObserver = nil }
        if let s = stallObs { NotificationCenter.default.removeObserver(s); stallObs = nil }
        if let f = failedToEndObs { NotificationCenter.default.removeObserver(f); failedToEndObs = nil }
        if let e = errorLogObs { NotificationCenter.default.removeObserver(e); errorLogObs = nil }
        player.pause()
        player.replaceCurrentItem(with: nil)
        if deactivateAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        isPlaying = false
        isBuffering = false
        isApplyingResume = false
        hasStartedPlayingOnce = false
        lastObservedTime = 0
        currentWatchKey = ""
    }
}

struct CinemaPlayerView: View {
    let stream: MovieStreamResult
    let meta: [String: Any]?
    let hasNextEpisode: Bool
    let onNextEpisode: (() -> Void)?
    var onRetryExtract: (() -> Void)? = nil
    let onClose: () -> Void

    @StateObject private var vm = PlayerViewModel()
    @ObservedObject private var orientationManager = OrientationManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var showControls = true
    @State private var hideTask: DispatchWorkItem?
    @State private var loadedSessionID: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VideoLayerView(player: vm.player)
                .ignoresSafeArea()
                .onTapGesture { toggleControls() }

            if vm.isBuffering && vm.errorMessage == nil {
                VStack(spacing: 6) {
                    ProgressView("Yükleniyor...")
                        .tint(.white)
                        .foregroundColor(.white)
                    Text(vm.loadingStageText)
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.white.opacity(0.75))
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 12))
            }

            if let err = vm.errorMessage {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundColor(.red)
                    Text(err)
                        .font(.footnote)
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    HStack(spacing: 12) {
                        Button("Tekrar Dene") {
                            if !vm.retryCurrentStream() {
                                if let onRetry = onRetryExtract {
                                    vm.stop()
                                    onRetry()
                                } else {
                                    vm.load(stream: stream, meta: meta, hasNext: hasNextEpisode)
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent).tint(.pink)

                        Button("Kapat") {
                            vm.stop()
                            OrientationManager.shared.lockPortrait()
                            onClose()
                        }
                        .buttonStyle(.bordered).tint(.white)
                    }
                }
                .padding(20)
                .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 14))
                .padding()
            }

            if showControls {
                VStack {
                    // Top bar
                    HStack(spacing: 12) {
                        Button {
                            vm.stop()
                            OrientationManager.shared.lockPortrait()
                            onClose()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.title2)
                                .foregroundColor(.white)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(stream.title)
                                .font(.subheadline.bold())
                                .foregroundColor(.white)
                                .lineLimit(1)
                            Text("\(stream.resolutionLabel) • \(stream.sourceLabel)")
                                .font(.caption2)
                                .foregroundColor(.white.opacity(0.75))
                        }
                        Spacer()

                        if !vm.audioOptions.isEmpty {
                            Menu {
                                ForEach(Array(vm.audioOptions.enumerated()), id: \.offset) { idx, opt in
                                    Button {
                                        vm.selectAudio(index: idx)
                                    } label: {
                                        Label(opt.displayName, systemImage: vm.selectedAudioIndex == idx ? "checkmark" : "")
                                    }
                                }
                            } label: {
                                Image(systemName: "waveform")
                                    .font(.title3)
                                    .foregroundColor(.white)
                                    .padding(6)
                            }
                        }

                        if !vm.subtitleOptions.isEmpty {
                            Menu {
                                Button {
                                    vm.selectSubtitle(index: -1)
                                } label: {
                                    Label("Kapalı", systemImage: vm.selectedSubtitleIndex == -1 ? "checkmark" : "")
                                }
                                ForEach(Array(vm.subtitleOptions.enumerated()), id: \.offset) { idx, opt in
                                    Button {
                                        vm.selectSubtitle(index: idx)
                                    } label: {
                                        Label(opt.displayName, systemImage: vm.selectedSubtitleIndex == idx ? "checkmark" : "")
                                    }
                                }
                            } label: {
                                Image(systemName: vm.selectedSubtitleIndex >= 0 ? "captions.bubble.fill" : "captions.bubble")
                                    .font(.title3)
                                    .foregroundColor(vm.selectedSubtitleIndex >= 0 ? .pink : .white)
                                    .padding(6)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.65))

                    Spacer()

                    // Center transport
                    HStack(spacing: 42) {
                        Button { vm.skip(by: -10); scheduleAutoHide() } label: {
                            Image(systemName: "gobackward.10").font(.system(size: 32)).foregroundColor(.white)
                        }
                        Button { vm.togglePlayPause(); scheduleAutoHide() } label: {
                            Image(systemName: vm.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 56)).foregroundColor(.white)
                        }
                        Button { vm.skip(by: 10); scheduleAutoHide() } label: {
                            Image(systemName: "goforward.10").font(.system(size: 32)).foregroundColor(.white)
                        }
                    }

                    Spacer()

                    // Next episode button
                    if vm.showNextEpisodeButton, let onNext = onNextEpisode {
                        HStack {
                            Spacer()
                            Button {
                                vm.stop()
                                onNext()
                            } label: {
                                Label("Sonraki Bölüm", systemImage: "forward.end.fill")
                                    .font(.subheadline.bold())
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.pink)
                            .padding(.trailing, 16)
                        }
                    }

                    // Bottom seek bar + rotate button
                    VStack(spacing: 6) {
                        Slider(
                            value: Binding(
                                get: { vm.currentTime },
                                set: { vm.currentTime = $0 }
                            ),
                            in: 0...max(1, vm.duration),
                            onEditingChanged: { editing in
                                vm.isSeeking = editing
                                if !editing { vm.seek(to: vm.currentTime); scheduleAutoHide() }
                            }
                        )
                        .tint(.pink)

                        HStack(spacing: 12) {
                            Text(formatDuration(vm.currentTime))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.white.opacity(0.85))
                            Spacer()
                            Text(formatDuration(vm.duration))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.white.opacity(0.85))
                            Button {
                                OrientationManager.shared.toggleLandscape()
                                scheduleAutoHide()
                            } label: {
                                Image(systemName: orientationManager.isLandscape
                                      ? "arrow.down.right.and.arrow.up.left"
                                      : "rectangle.landscape.rotate")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 40, height: 34)
                                    .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(orientationManager.isLandscape ? "Dikey Moda Dön" : "Yan İzle")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 12)
                    .background(Color.black.opacity(0.65))
                }
            }
        }
        .statusBarHidden(true)
        .onAppear {
            OrientationManager.shared.allowLandscape()
            if loadedSessionID != stream.sessionID || vm.player.currentItem == nil {
                loadedSessionID = stream.sessionID
                vm.load(stream: stream, meta: meta, hasNext: hasNextEpisode)
            }
            scheduleAutoHide()
        }
        .onDisappear {
            loadedSessionID = nil
            vm.stop()
            OrientationManager.shared.lockPortrait()
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase != .active {
                vm.saveProgressNow(forceSync: true)
            }
        }
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
        if showControls { scheduleAutoHide() }
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        let task = DispatchWorkItem {
            if vm.isPlaying {
                withAnimation(.easeInOut(duration: 0.25)) { showControls = false }
            }
        }
        hideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: task)
    }
}

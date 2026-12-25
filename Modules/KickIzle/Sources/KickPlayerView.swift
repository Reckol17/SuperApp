import SwiftUI
import AVFoundation
import UIKit

// MARK: - AVPlayerLayer Wrapper (Unique Type Name — Zero Collision with FilmIzle)

final class KickPlayerContainerUIView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct KickVideoLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> KickPlayerContainerUIView {
        let v = KickPlayerContainerUIView()
        v.backgroundColor = .black
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.player = player
        return v
    }

    func updateUIView(_ uiView: KickPlayerContainerUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }
}

// MARK: - VOD Player ViewModel (3-Stage Loading, 15s Timeout, Speed/Quality/Seek, Clean Shutdown)

final class KickPlayerViewModel: ObservableObject {
    let player = AVPlayer()

    static let speedOptions: [Float] = [1.0, 1.25, 1.5, 2.0]

    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isBuffering = true
    @Published var loadingStageText = "1/3 Kanal/API doğrulanıyor"
    @Published var errorMessage: String?
    @Published var isMuted = false
    @Published var playbackSpeed: Float = 1.0
    @Published var activeQualityLabel: String = ""

    var isSeeking = false

    private var timeObserver: Any?
    private var statusObs: NSKeyValueObservation?
    private var timeControlObs: NSKeyValueObservation?
    private var stallObs: NSObjectProtocol?
    private var failedToEndObs: NSObjectProtocol?
    private var errorLogObs: NSObjectProtocol?
    private var loadTimeoutWorkItem: DispatchWorkItem?
    private var lifecycleObservers: [NSObjectProtocol] = []

    private var currentStream: KickStreamResult?
    private var pendingResume: Int = 0
    private var isApplyingResume = false
    private var lastSavedTick = 0

    deinit {
        removeLifecycleObservers()
    }

    private func technicalErrorDetail(item: AVPlayerItem?, fallback: String) -> String {
        var parts: [String] = []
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
        return parts.isEmpty ? fallback : parts.joined(separator: " • ")
    }

    func load(stream: KickStreamResult, resumeOverride: Int? = nil) {
        stop(deactivateAudioSession: false)
        loadingStageText = "2/3 Akış/Proxy hazırlanıyor"
        errorMessage = nil
        isBuffering = true
        activeQualityLabel = stream.chosenLabel

        guard KickLocalProxyServer.shared.ensureRunning() else {
            isBuffering = false
            errorMessage = "2/3 Akış/Proxy başlatılamadı (port alınamadı)."
            return
        }

        if stream.proxyURL.host == "127.0.0.1" {
            let expectedPort = Int(KickLocalProxyServer.shared.port)
            if stream.proxyURL.port != expectedPort || !KickLocalProxyServer.shared.hasSession(stream.sessionID) {
                isBuffering = false
                errorMessage = "2/3 Proxy oturumu yenilenmeli (port/oturum uyumsuz). Tekrar dene."
                return
            }
        }

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
        UIApplication.shared.isIdleTimerDisabled = true

        currentStream = stream
        pendingResume = resumeOverride ?? KickWatchHistoryStore.shared.getResumeSeconds(watchKey: stream.uuid)
        isApplyingResume = pendingResume > 0
        lastSavedTick = pendingResume
        loadingStageText = "3/3 Oynatıcı bağlanıyor"

        installLifecycleObservers()

        let asset = AVURLAsset(url: stream.proxyURL)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 30.0
        player.automaticallyWaitsToMinimizeStalling = true
        player.isMuted = isMuted
        player.replaceCurrentItem(with: item)

        scheduleLoadTimeout(for: item)

        statusObs = item.observe(\.status, options: [.new, .initial]) { [weak self] obs, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch obs.status {
                case .readyToPlay:
                    self.loadingStageText = "3/3 Oynatıcı hazır"
                    let dur = CMTimeGetSeconds(obs.duration)
                    if dur.isFinite && dur > 0 {
                        self.duration = dur
                    } else if let metaDur = stream.meta["duration"] as? Int, metaDur > 0 {
                        self.duration = Double(metaDur)
                    }
                    if self.pendingResume > 0 {
                        let sec = Double(self.pendingResume)
                        self.pendingResume = 0
                        self.currentTime = sec
                        self.player.seek(
                            to: CMTime(seconds: sec, preferredTimescale: 600),
                            toleranceBefore: .zero,
                            toleranceAfter: .zero
                        ) { [weak self] _ in
                            DispatchQueue.main.async {
                                guard let self = self else { return }
                                self.isApplyingResume = false
                                self.lastSavedTick = Int(sec)
                                self.player.play()
                                if self.playbackSpeed != 1.0 {
                                    self.player.rate = self.playbackSpeed
                                }
                                self.isPlaying = true
                            }
                        }
                    } else {
                        self.isApplyingResume = false
                        if self.player.timeControlStatus == .playing {
                            self.cancelLoadTimeout()
                            self.isBuffering = false
                        } else if self.player.rate == 0 {
                            self.player.play()
                            if self.playbackSpeed != 1.0 {
                                self.player.rate = self.playbackSpeed
                            }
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

        timeControlObs = player.observe(\.timeControlStatus, options: [.new, .old]) { [weak self] p, change in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let playingNow = (p.timeControlStatus == .playing)
                self.isPlaying = playingNow
                if playingNow {
                    self.cancelLoadTimeout()
                    self.isBuffering = false
                } else if p.timeControlStatus == .waitingToPlayAtSpecifiedRate && self.errorMessage == nil {
                    self.isBuffering = true
                    self.loadingStageText = "3/3 Oynatıcı tamponluyor"
                    if let curItem = p.currentItem {
                        self.scheduleLoadTimeout(for: curItem)
                    }
                }
                if let pErr = p.error {
                    self.cancelLoadTimeout()
                    self.isBuffering = false
                    self.errorMessage = self.technicalErrorDetail(item: p.currentItem, fallback: pErr.localizedDescription)
                }
                if change.oldValue == .playing && p.timeControlStatus == .paused {
                    self.saveProgressNow()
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

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            guard let self = self, !self.isSeeking, !self.isApplyingResume, let item = self.player.currentItem else { return }
            let cur = CMTimeGetSeconds(time)
            let dur = CMTimeGetSeconds(item.duration)
            let playingNow = self.player.rate > 0 && self.player.timeControlStatus == .playing
            self.isPlaying = playingNow
            if playingNow && self.isBuffering {
                self.cancelLoadTimeout()
                self.isBuffering = false
            }
            if cur.isFinite { self.currentTime = max(0, cur) }
            if dur.isFinite && dur > 0 { self.duration = dur }

            if let st = self.currentStream, cur.isFinite {
                let curInt = Int(cur)
                if curInt >= 10 && abs(curInt - self.lastSavedTick) >= 5 {
                    self.lastSavedTick = curInt
                    let dInt = (dur.isFinite && dur > 0) ? Int(dur) : (st.meta["duration"] as? Int ?? 0)
                    KickWatchHistoryStore.shared.saveProgress(
                        watchKey: st.uuid,
                        position: curInt,
                        duration: dInt,
                        meta: st.meta
                    )
                }
            }
        }

        stallObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let self = self else { return }
                self.player.play()
                if self.playbackSpeed != 1.0 {
                    self.player.rate = self.playbackSpeed
                }
            }
        }

        if !isApplyingResume {
            player.play()
            isPlaying = true
        }
    }

    func switchVariant(_ variant: KickVariant) {
        guard let st = currentStream, KickLocalProxyServer.shared.ensureRunning() else { return }
        let savedSec = Int(currentTime)
        let sid = KickLocalProxyServer.shared.registerSession(variants: st.variants, chosen: variant)
        guard let newProxyURL = KickLocalProxyServer.shared.masterURL(for: sid) else { return }

        KickWatchHistoryStore.shared.setPreferredQuality(variant.label)
        let updated = KickStreamResult(
            uuid: st.uuid,
            channelSlug: st.channelSlug,
            title: st.title,
            masterURL: st.masterURL,
            proxyURL: newProxyURL,
            sessionID: sid,
            variants: st.variants,
            chosenLabel: variant.label,
            meta: st.meta
        )
        load(stream: updated, resumeOverride: savedSec)
    }

    func setSpeed(_ speed: Float) {
        playbackSpeed = speed
        if player.rate > 0 {
            player.rate = speed
        }
    }

    func toggleMute() {
        isMuted.toggle()
        player.isMuted = isMuted
    }

    func togglePlayPause() {
        if player.rate > 0 {
            player.pause()
            isPlaying = false
            UIApplication.shared.isIdleTimerDisabled = false
            saveProgressNow()
        } else {
            player.play()
            if playbackSpeed != 1.0 {
                player.rate = playbackSpeed
            }
            isPlaying = true
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, duration > 0 ? duration : seconds))
        currentTime = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                self?.saveProgressNow()
            }
        }
    }

    func skip(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func saveProgressNow() {
        guard let st = currentStream, !st.uuid.isEmpty, !isApplyingResume else { return }
        let rawCur = CMTimeGetSeconds(player.currentTime())
        let cur = (rawCur.isFinite && rawCur >= 0) ? rawCur : currentTime
        let curInt = Int(cur)
        guard curInt >= 10 else { return }
        let rawDur = player.currentItem.map { CMTimeGetSeconds($0.duration) } ?? duration
        let durInt = (rawDur.isFinite && rawDur > 0) ? Int(rawDur) : (st.meta["duration"] as? Int ?? 0)
        lastSavedTick = curInt
        KickWatchHistoryStore.shared.saveProgress(watchKey: st.uuid, position: curInt, duration: durInt, meta: st.meta)
    }

    func retryCurrentStream() -> Bool {
        guard let st = currentStream else { return false }
        if st.proxyURL.host == "127.0.0.1" {
            let expectedPort = Int(KickLocalProxyServer.shared.port)
            if !KickLocalProxyServer.shared.isRunning || st.proxyURL.port != expectedPort || !KickLocalProxyServer.shared.hasSession(st.sessionID) {
                return false
            }
        }
        load(stream: st, resumeOverride: Int(currentTime))
        return true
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
                self?.saveProgressNow()
            }
        }
        let shutdownObs = NotificationCenter.default.addObserver(forName: .kickIzleForceShutdown, object: nil, queue: .main) { [weak self] _ in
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

    private func cancelLoadTimeout() {
        loadTimeoutWorkItem?.cancel()
        loadTimeoutWorkItem = nil
    }

    private func scheduleLoadTimeout(for item: AVPlayerItem) {
        cancelLoadTimeout()
        let work = DispatchWorkItem { [weak self, weak item] in
            guard let self = self, let item = item, self.player.currentItem === item else { return }
            let notPlayingYet = (item.status != .readyToPlay) || (self.player.timeControlStatus != .playing)
            if notPlayingYet && self.errorMessage == nil {
                self.isBuffering = false
                self.isApplyingResume = false
                self.errorMessage = self.technicalErrorDetail(
                    item: item,
                    fallback: "15 sn zaman aşımı (\(self.loadingStageText)). Akış yanıt vermedi."
                )
            }
        }
        loadTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15.0, execute: work)
    }

    func stop(deactivateAudioSession: Bool = true) {
        saveProgressNow()
        removeLifecycleObservers()
        cancelLoadTimeout()
        UIApplication.shared.isIdleTimerDisabled = false
        statusObs?.invalidate(); statusObs = nil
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
        isApplyingResume = false
    }
}

// MARK: - Kick Cinema VOD Player View

struct KickCinemaPlayerView: View {
    let stream: KickStreamResult
    var onRetryExtract: (() -> Void)? = nil
    let onClose: () -> Void

    @StateObject private var vm = KickPlayerViewModel()
    @ObservedObject private var orientationManager = OrientationManager.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var showControls = true
    @State private var hideTask: DispatchWorkItem?
    @State private var loadedSessionID: String?
    @State private var activeSeekSide: Int = 0
    @State private var accumulatedSeek: Int = 0
    @State private var seekPulse = false
    @State private var seekResetTask: DispatchWorkItem?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            KickVideoLayerView(player: vm.player)
                .ignoresSafeArea()

            // Double-tap seek layer (below controls & slider)
            GeometryReader { geo in
                let sideWidth = geo.size.width * 0.35
                let centerWidth = max(0, geo.size.width - sideWidth * 2)
                HStack(spacing: 0) {
                    Color.clear
                        .frame(width: sideWidth, height: geo.size.height)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { triggerSeek(side: -1) }
                        .onTapGesture(count: 1) { handleZoneTap(side: -1) }

                    Color.clear
                        .frame(width: centerWidth, height: geo.size.height)
                        .contentShape(Rectangle())
                        .onTapGesture { toggleControls() }

                    Color.clear
                        .frame(width: sideWidth, height: geo.size.height)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { triggerSeek(side: 1) }
                        .onTapGesture(count: 1) { handleZoneTap(side: 1) }
                }
            }
            .ignoresSafeArea()

            if activeSeekSide != 0 {
                seekFeedbackOverlay
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            if vm.isBuffering && vm.errorMessage == nil {
                VStack(spacing: 6) {
                    ProgressView("Yükleniyor...")
                        .tint(KickTheme.kickGreen)
                        .foregroundColor(.white)
                    Text(vm.loadingStageText)
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.white.opacity(0.78))
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 12))
            }

            if let err = vm.errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title)
                        .foregroundColor(.red)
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
                                    vm.load(stream: stream)
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(KickTheme.kickGreen)
                        .foregroundColor(.black)

                        Button("Kapat") {
                            closePlayer()
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                    }
                }
                .padding(18)
                .background(.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 14))
                .padding()
            }

            if showControls {
                controlsOverlay
            }

            if showControls && vm.errorMessage == nil && !vm.isBuffering {
                Button { vm.togglePlayPause(); scheduleAutoHide() } label: {
                    Image(systemName: vm.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 56))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.45), radius: 6, x: 0, y: 2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(vm.isPlaying ? "Duraklat" : "Oynat")
            }
        }
        .statusBarHidden(true)
        .onAppear {
            OrientationManager.shared.allowLandscape()
            if loadedSessionID != stream.sessionID {
                loadedSessionID = stream.sessionID
                vm.load(stream: stream)
            }
            scheduleAutoHide()
        }
        .onDisappear {
            seekResetTask?.cancel()
            hideTask?.cancel()
            vm.stop()
            OrientationManager.shared.lockPortrait()
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase != .active {
                vm.saveProgressNow()
            }
        }
    }

    private var controlsOverlay: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 10) {
                Button { closePlayer() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(stream.title)
                        .font(.subheadline.bold())
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Text("\(vm.activeQualityLabel) • VideoToolbox")
                        .font(.caption2.monospaced())
                        .foregroundColor(KickTheme.kickGreen)
                }

                Spacer()

                if !stream.variants.isEmpty {
                    Menu {
                        ForEach(stream.variants) { v in
                            Button {
                                vm.switchVariant(v)
                                scheduleAutoHide()
                            } label: {
                                Label(v.label, systemImage: vm.activeQualityLabel == v.label ? "checkmark" : "")
                            }
                        }
                    } label: {
                        Text(vm.activeQualityLabel.isEmpty ? "Kalite" : vm.activeQualityLabel)
                            .font(.caption.bold())
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 7))
                    }
                }

                Menu {
                    ForEach(KickPlayerViewModel.speedOptions, id: \.self) { spd in
                        Button {
                            vm.setSpeed(spd)
                            scheduleAutoHide()
                        } label: {
                            Label(String(format: "%.2gx", spd), systemImage: vm.playbackSpeed == spd ? "checkmark" : "")
                        }
                    }
                } label: {
                    Text(String(format: "%.2gx", vm.playbackSpeed))
                        .font(.caption.bold().monospacedDigit())
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 7))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.68))

            Spacer()

            // Bottom seek bar + mute + safe-area Yan İzle / Döndür button
            VStack(spacing: 6) {
                Slider(
                    value: Binding(
                        get: { vm.currentTime },
                        set: { vm.currentTime = $0 }
                    ),
                    in: 0...max(1, vm.duration),
                    onEditingChanged: { editing in
                        vm.isSeeking = editing
                        if !editing {
                            vm.seek(to: vm.currentTime)
                            scheduleAutoHide()
                        }
                    }
                )
                .tint(KickTheme.kickGreen)

                HStack(spacing: 12) {
                    Text("\(kickFormatClock(vm.currentTime)) / \(kickFormatClock(vm.duration))")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.white.opacity(0.9))

                    Spacer()

                    Button {
                        vm.toggleMute()
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: vm.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 32)
                            .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)

                    // iOS 17+ Safe-Area Yan İzle / Döndür Button (works even with Portrait Lock ON)
                    Button {
                        OrientationManager.shared.toggleLandscape()
                        scheduleAutoHide()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: orientationManager.isLandscape
                                  ? "arrow.down.right.and.arrow.up.left"
                                  : "rectangle.landscape.rotate")
                                .font(.system(size: 15, weight: .semibold))
                            Text(orientationManager.isLandscape ? "Dikey" : "Yan İzle")
                                .font(.caption2.bold())
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                        .background(Color.white.opacity(0.20), in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(orientationManager.isLandscape ? "Dikey Moda Dön" : "Yan İzle")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 12)
            .background(Color.black.opacity(0.70))
        }
    }

    private var seekFeedbackOverlay: some View {
        GeometryReader { geo in
            HStack {
                if activeSeekSide == -1 {
                    seekIndicatorBadge(seconds: accumulatedSeek, isForward: false)
                        .frame(width: geo.size.width * 0.35, height: geo.size.height)
                    Spacer()
                } else if activeSeekSide == 1 {
                    Spacer()
                    seekIndicatorBadge(seconds: accumulatedSeek, isForward: true)
                        .frame(width: geo.size.width * 0.35, height: geo.size.height)
                }
            }
        }
        .ignoresSafeArea()
    }

    private func seekIndicatorBadge(seconds: Int, isForward: Bool) -> some View {
        let label = seconds > 0 ? "+\(seconds) sn" : "\(seconds) sn"
        return VStack(spacing: 5) {
            Image(systemName: isForward ? "forward.fill" : "backward.fill")
                .font(.title3.bold())
                .foregroundColor(.white)
                .scaleEffect(seekPulse ? 1.12 : 0.92)
            Text(label)
                .font(.caption.bold().monospacedDigit())
                .foregroundColor(.white)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Color.black.opacity(0.55), in: Capsule())
    }

    private func handleZoneTap(side: Int) {
        if activeSeekSide == side {
            triggerSeek(side: side)
        } else {
            toggleControls()
        }
    }

    private func triggerSeek(side: Int) {
        let delta = side * 10
        if activeSeekSide == side {
            accumulatedSeek += delta
        } else {
            activeSeekSide = side
            accumulatedSeek = delta
        }
        vm.skip(by: Double(delta))
        seekPulse = false
        withAnimation(.easeOut(duration: 0.16)) {
            seekPulse = true
        }
        if showControls { scheduleAutoHide() }

        seekResetTask?.cancel()
        let task = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.22)) {
                activeSeekSide = 0
                accumulatedSeek = 0
                seekPulse = false
            }
        }
        seekResetTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: task)
    }

    private func closePlayer() {
        seekResetTask?.cancel()
        hideTask?.cancel()
        vm.stop()
        OrientationManager.shared.lockPortrait()
        onClose()
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) {
            showControls.toggle()
        }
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

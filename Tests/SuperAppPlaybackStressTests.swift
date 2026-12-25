import XCTest
import AVFoundation
import CoreVideo
import Network
@testable import SuperApp

// MARK: - Temporary Local Upstream HTTP Server (NWListener)

private final class TestUpstreamHTTPServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.reckol17.superapp.test.upstream")
    private let lock = NSLock()
    private var routes: [String: (contentType: String, data: Data)] = [:]
    private(set) var port: UInt16 = 0

    func setRoute(_ path: String, contentType: String, data: Data) {
        lock.lock()
        routes[path] = (contentType, data)
        lock.unlock()
    }

    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: .any)
        let readySem = DispatchSemaphore(value: 0)
        var startErr: Error?

        l.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.port = l.port?.rawValue ?? 0
                readySem.signal()
            case .failed(let err):
                startErr = err
                readySem.signal()
            default:
                break
            }
        }

        l.newConnectionHandler = { [weak self] conn in
            self?.handle(connection: conn)
        }

        self.listener = l
        l.start(queue: queue)

        if readySem.wait(timeout: .now() + 5) == .timedOut {
            l.cancel()
            throw NSError(domain: "TestUpstreamHTTPServer", code: -1, userInfo: [NSLocalizedDescriptionKey: "NWListener ready timeout"])
        }
        if let err = startErr {
            throw err
        }
        guard port > 0 else {
            throw NSError(domain: "TestUpstreamHTTPServer", code: -2, userInfo: [NSLocalizedDescriptionKey: "NWListener port is 0"])
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
    }

    private func handle(connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self = self else { connection.cancel(); return }
            if error != nil { connection.cancel(); return }
            var acc = buffer
            if let d = data { acc.append(d) }
            let terminator = Data([13, 10, 13, 10])
            if acc.range(of: terminator) != nil || isComplete {
                self.respond(to: acc, on: connection)
            } else {
                self.receiveRequest(on: connection, buffer: acc)
            }
        }
    }

    private func respond(to rawData: Data, on connection: NWConnection) {
        guard let reqStr = String(data: rawData, encoding: .utf8) else {
            connection.cancel()
            return
        }
        let lines = reqStr.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").components(separatedBy: " ")
        guard parts.count >= 2 else { connection.cancel(); return }
        let method = parts[0].uppercased()
        let path = parts[1].components(separatedBy: "?").first ?? "/"

        var rangeHeader: String?
        for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
            rangeHeader = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
        }

        lock.lock()
        let entry = routes[path]
        lock.unlock()

        guard let item = entry else {
            let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let fullData = item.data
        var status = "200 OK"
        var body = fullData
        var extraHeaders = ""

        if let rng = rangeHeader, rng.lowercased().hasPrefix("bytes="), !fullData.isEmpty {
            let spec = rng.dropFirst(6).components(separatedBy: ",")[0]
            let bounds = spec.components(separatedBy: "-")
            if bounds.count == 2 {
                let total = fullData.count
                let start = Int(bounds[0]) ?? 0
                let endReq = bounds[1].isEmpty ? (total - 1) : (Int(bounds[1]) ?? (total - 1))
                let clampedStart = max(0, min(start, total - 1))
                let clampedEnd = max(clampedStart, min(endReq, total - 1))
                body = fullData.subdata(in: clampedStart..<(clampedEnd + 1))
                status = "206 Partial Content"
                extraHeaders = "Content-Range: bytes \(clampedStart)-\(clampedEnd)/\(total)\r\n"
            }
        }

        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(item.contentType)\r\nAccept-Ranges: bytes\r\n\(extraHeaders)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8)
        if method != "HEAD" {
            payload.append(body)
        }
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

// MARK: - Valid Test MP4 Generator (AVAssetWriter)

private enum TestMediaFactory {
    static func generateTestMP4Data(durationSeconds: Double = 2.0, fps: Int32 = 15) throws -> Data {
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_media_\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: outURL) }

        let width = 128
        let height = 128
        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        XCTAssertTrue(writer.canAdd(input), "AVAssetWriter cannot add video input")
        writer.add(input)
        XCTAssertTrue(writer.startWriting(), "AVAssetWriter startWriting failed: \(writer.error?.localizedDescription ?? "unknown")")
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int(durationSeconds * Double(fps))
        for frame in 0..<totalFrames {
            while !input.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.005)
            }
            var pbOpt: CVPixelBuffer?
            if let pool = adaptor.pixelBufferPool {
                CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOpt)
            } else {
                CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pbOpt)
            }
            guard let pb = pbOpt else {
                throw NSError(domain: "TestMediaFactory", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to create CVPixelBuffer"])
            }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
                memset(base, Int32((frame * 9) % 255), bytesPerRow * height)
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            let pts = CMTime(value: CMTimeValue(frame), timescale: fps)
            XCTAssertTrue(adaptor.append(pb, withPresentationTime: pts), "Failed appending frame \(frame)")
        }

        input.markAsFinished()
        let finishSem = DispatchSemaphore(value: 0)
        writer.finishWriting {
            finishSem.signal()
        }
        _ = finishSem.wait(timeout: .now() + 10)
        if writer.status != .completed {
            throw writer.error ?? NSError(domain: "TestMediaFactory", code: -2, userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter status \(writer.status.rawValue)"])
        }
        return try Data(contentsOf: outURL)
    }
}

// MARK: - 5 Mandatory Automated Stress Tests

final class SuperAppPlaybackStressTests: XCTestCase {
    private var upstream: TestUpstreamHTTPServer!
    private var sampleMP4Data: Data!

    override func setUpWithError() throws {
        try super.setUpWithError()
        LocalProxyServer.shared.allowLoopbackUpstream = true
        sampleMP4Data = try TestMediaFactory.generateTestMP4Data(durationSeconds: 2.0, fps: 15)
        XCTAssertGreaterThan(sampleMP4Data.count, 1024, "Generated MP4 must be non-trivial")

        upstream = TestUpstreamHTTPServer()
        upstream.setRoute("/video.mp4", contentType: "video/mp4", data: sampleMP4Data)
        // Fake TS segment disguised as image/jpeg (mirrors real HDFilmKedisi CDN behavior)
        let fakeSegment = Data((0..<8192).map { UInt8($0 & 0xFF) })
        upstream.setRoute("/seg0.jpg", contentType: "image/jpeg", data: fakeSegment)
        try upstream.start()
    }

    override func tearDownWithError() throws {
        upstream?.stop()
        upstream = nil
        LocalProxyServer.shared.allowLoopbackUpstream = false
        LocalProxyServer.shared.shutdownAndCleanup()
        try super.tearDownWithError()
    }

    // MARK: Test 1 — Proxy Start/Stop Restart Stress (5 consecutive cycles)
    func test1_ProxyStartStopRestartStress() throws {
        let proxy = LocalProxyServer.shared
        proxy.stop()

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: cfg)

        for cycle in 1...5 {
            XCTAssertTrue(proxy.start(), "Cycle \(cycle): start() failed")
            XCTAssertTrue(proxy.isRunning, "Cycle \(cycle): isRunning must be true")
            XCTAssertGreaterThan(proxy.port, 0, "Cycle \(cycle): port must be > 0")

            // Write a probe file and verify the new accept loop immediately serves HTTP 200
            let sid = "cycle_\(cycle)"
            let dir = proxy.rootDir.appendingPathComponent(sid, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let payload = "#EXTM3U\n#CYCLE \(cycle)\n"
            try payload.write(to: dir.appendingPathComponent("master.m3u8"), atomically: true, encoding: .utf8)

            let exp = expectation(description: "Cycle \(cycle) HTTP 200")
            var gotStatus = 0
            var gotBody = ""
            session.dataTask(with: proxy.masterURL(for: sid)) { data, resp, err in
                XCTAssertNil(err, "Cycle \(cycle) request error: \(String(describing: err))")
                gotStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
                gotBody = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                exp.fulfill()
            }.resume()
            wait(for: [exp], timeout: 5)

            XCTAssertEqual(gotStatus, 200, "Cycle \(cycle): expected HTTP 200")
            XCTAssertEqual(gotBody, payload, "Cycle \(cycle): body mismatch")

            proxy.stop()
            XCTAssertFalse(proxy.isRunning, "Cycle \(cycle): isRunning must be false after stop()")
            XCTAssertEqual(proxy.port, 0, "Cycle \(cycle): port must be 0 after stop()")
        }
    }

    // MARK: Test 2 — Concurrent Proxy & Range/HLS Stress (>= 10 HTTP 200 & 206 requests)
    func test2_ConcurrentProxyRangeAndHLSStress() throws {
        let proxy = LocalProxyServer.shared
        XCTAssertTrue(proxy.ensureRunning())

        let upstreamMP4 = "http://127.0.0.1:\(upstream.port)/video.mp4"
        let upstreamSeg = "http://127.0.0.1:\(upstream.port)/seg0.jpg"
        let proxiedMP4URL = URL(string: proxy.proxySegmentURL(for: upstreamMP4, route: "seg.mp4"))!
        let proxiedSegURL = URL(string: proxy.proxySegmentURL(for: upstreamSeg, route: "seg.ts"))!

        // Also stage an HLS playlist in proxy rootDir referencing the proxied segment
        let sid = "hls_stress_\(UUID().uuidString.prefix(6))"
        let sDir = proxy.rootDir.appendingPathComponent(sid, isDirectory: true)
        try FileManager.default.createDirectory(at: sDir, withIntermediateDirectories: true)
        let m3u8 = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:2.0,\n\(proxiedSegURL.absoluteString)\n#EXT-X-ENDLIST\n"
        try m3u8.write(to: sDir.appendingPathComponent("master.m3u8"), atomically: true, encoding: .utf8)
        let masterURL = proxy.masterURL(for: sid)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.httpMaximumConnectionsPerHost = 12
        let session = URLSession(configuration: cfg)

        let group = DispatchGroup()
        let errLock = NSLock()
        var errors: [String] = []

        // 12 concurrent requests: mix of HLS .m3u8 (200), full MP4 (200), Range MP4 (206), and image/jpeg->video/mp2t segment (200 & 206)
        for i in 0..<12 {
            group.enter()
            var req: URLRequest
            let expect206: Bool
            if i % 4 == 0 {
                req = URLRequest(url: masterURL)
                expect206 = false
            } else if i % 4 == 1 {
                req = URLRequest(url: proxiedMP4URL)
                expect206 = false
            } else if i % 4 == 2 {
                req = URLRequest(url: proxiedMP4URL)
                req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
                expect206 = true
            } else {
                req = URLRequest(url: proxiedSegURL)
                req.setValue("bytes=100-611", forHTTPHeaderField: "Range")
                expect206 = true
            }

            session.dataTask(with: req) { data, resp, err in
                defer { group.leave() }
                if let err = err {
                    errLock.lock(); errors.append("Req \(i) err: \(err.localizedDescription)"); errLock.unlock()
                    return
                }
                guard let http = resp as? HTTPURLResponse, let data = data else {
                    errLock.lock(); errors.append("Req \(i) missing HTTP response"); errLock.unlock()
                    return
                }
                let expectedStatus = expect206 ? 206 : 200
                if http.statusCode != expectedStatus {
                    errLock.lock(); errors.append("Req \(i) status \(http.statusCode) != \(expectedStatus)"); errLock.unlock()
                }
                if i % 4 == 1 && data.count != self.sampleMP4Data.count {
                    errLock.lock(); errors.append("Req \(i) MP4 full size mismatch"); errLock.unlock()
                }
                if i % 4 == 2 && data.count != 1024 {
                    errLock.lock(); errors.append("Req \(i) MP4 range size \(data.count) != 1024"); errLock.unlock()
                }
                if i % 4 == 3 {
                    let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                    if ct != "video/mp2t" {
                        errLock.lock(); errors.append("Req \(i) seg Content-Type \(ct) != video/mp2t"); errLock.unlock()
                    }
                    if data.count != 512 {
                        errLock.lock(); errors.append("Req \(i) seg range size \(data.count) != 512"); errLock.unlock()
                    }
                }
            }.resume()
        }

        let waitRes = group.wait(timeout: .now() + 20)
        XCTAssertEqual(waitRes, .success, "Concurrent stress requests timed out")
        XCTAssertTrue(errors.isEmpty, "Proxy stress errors: \(errors.joined(separator: "; "))")
    }

    // MARK: Helper — Verify Real AVPlayer Playback Through LocalProxyServer
    private func verifyRealAVPlayerPlayback(label: String) throws -> (AVPlayer, AVPlayerItem) {
        let proxy = LocalProxyServer.shared
        XCTAssertTrue(proxy.ensureRunning(), "\(label): proxy must be running")

        let upstreamMP4 = "http://127.0.0.1:\(upstream.port)/video.mp4"
        let proxiedURL = URL(string: proxy.proxySegmentURL(for: upstreamMP4, route: "seg.mp4"))!

        let item = AVPlayerItem(url: proxiedURL)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true

        let readyExp = expectation(description: "\(label): AVPlayerItem readyToPlay")
        var fulfilledReady = false
        let statusObs = item.observe(\.status, options: [.new, .initial]) { obs, _ in
            if (obs.status == .readyToPlay || obs.status == .failed) && !fulfilledReady {
                fulfilledReady = true
                readyExp.fulfill()
            }
        }
        wait(for: [readyExp], timeout: 12)
        statusObs.invalidate()

        XCTAssertEqual(item.status, .readyToPlay, "\(label): item failed with \(item.error?.localizedDescription ?? "unknown")")
        XCTAssertNil(item.error, "\(label): item.error should be nil")

        player.play()

        let advanceExp = expectation(description: "\(label): currentTime > 0.2s")
        var advanced = false
        let timeObs = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main) { time in
            if CMTimeGetSeconds(time) > 0.2 && !advanced {
                advanced = true
                advanceExp.fulfill()
            }
        }
        wait(for: [advanceExp], timeout: 10)
        player.removeTimeObserver(timeObs)

        XCTAssertGreaterThan(CMTimeGetSeconds(player.currentTime()), 0.2, "\(label): playback time did not advance > 0.2s")
        XCTAssertNil(player.error, "\(label): player.error should be nil")
        XCTAssertNil(item.error, "\(label): item.error should be nil")
        return (player, item)
    }

    // MARK: Test 3 — Real AVPlayer Playback Test
    func test3_RealAVPlayerPlaybackThroughProxy() throws {
        let (player, _) = try verifyRealAVPlayerPlayback(label: "Test3")
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: Test 4 — Orientation & State Stress During Active Playback (10 transitions)
    func test4_OrientationAndStateStressDuringPlayback() throws {
        let (player, item) = try verifyRealAVPlayerPlayback(label: "Test4")
        let initialPort = LocalProxyServer.shared.port
        let initialPlayerID = ObjectIdentifier(player)

        for step in 1...10 {
            if step % 2 == 1 {
                OrientationManager.shared.lockLandscapeRight()
            } else {
                OrientationManager.shared.lockPortrait()
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertTrue(LocalProxyServer.shared.isRunning, "Step \(step): LocalProxyServer must not stop during rotation")
            XCTAssertEqual(LocalProxyServer.shared.port, initialPort, "Step \(step): LocalProxyServer port must remain stable")
            XCTAssertEqual(ObjectIdentifier(player), initialPlayerID, "Step \(step): AVPlayer identity must not reset")
            XCTAssertTrue(player.currentItem === item, "Step \(step): AVPlayerItem must remain attached")
            XCTAssertNil(player.error, "Step \(step): player.error must remain nil")
            XCTAssertNil(item.error, "Step \(step): item.error must remain nil")
        }

        OrientationManager.shared.lockPortrait()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: Test 5 — Module Exit Cleanup & Zero-Bloat Re-Entry Playback
    func test5_ModuleExitCleanupAndReentryPlayback() throws {
        // Launch module and stage a temporary file
        SuperAppResourceCleaner.cancelPendingCleanup()
        FilmIzleModule.bootstrapIfNeeded()
        XCTAssertTrue(LocalProxyServer.shared.isRunning)

        let dummyFile = LocalProxyServer.shared.rootDir.appendingPathComponent("stale_check.txt")
        try Data("stale".utf8).write(to: dummyFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dummyFile.path))

        // Exit module: triggers proxy shutdown + tmp cleanup
        FilmIzleModule.shutdown()
        SuperAppResourceCleaner.purgeTemporaryFilesAndCaches()

        // Allow async cleanup queue to complete
        let cleanupWait = expectation(description: "Cleanup completion")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            cleanupWait.fulfill()
        }
        wait(for: [cleanupWait], timeout: 3)

        XCTAssertFalse(LocalProxyServer.shared.isRunning, "Proxy must be stopped after module exit")
        XCTAssertEqual(LocalProxyServer.shared.port, 0, "Proxy port must be 0 after module exit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dummyFile.path), "Tmp files must be purged on exit")

        // Re-enter module and verify Test 3 passes cleanly from scratch
        SuperAppResourceCleaner.cancelPendingCleanup()
        FilmIzleModule.bootstrapIfNeeded()
        let (player, _) = try verifyRealAVPlayerPlayback(label: "Test5-Reentry")
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: Test 6 — DoH-Preferred Host Cache & Stale-While-Revalidate 6h TTL Non-Blocking
    func test6_DoHPreferredHostCacheAndStaleTTLNonBlocking() throws {
        DoHHTTPClient.shared.clearCache()
        DiziDomainFinder.clearCache()
        defer {
            DiziDomainFinder.clearCache()
            DoHHTTPClient.shared.clearCache()
        }

        // Preconfigured DoH-first domains must bypass direct DNS/TLS immediately
        XCTAssertTrue(DoHHTTPClient.shared.shouldUseDoHFirst(for: "dizi91.life"))
        XCTAssertTrue(DoHHTTPClient.shared.isDoHPreferred("dizi91.life"))
        XCTAssertTrue(DoHHTTPClient.shared.shouldUseDoHFirst(for: "dizipal2169.com"))
        XCTAssertTrue(DoHHTTPClient.shared.shouldUseDoHFirst(for: "dizipalorjinal35.com"))
        XCTAssertFalse(DoHHTTPClient.shared.shouldUseDoHFirst(for: "127.0.0.1"))

        // Direct TLS/DNS failure marking must persist in dohPreferredHosts
        XCTAssertFalse(DoHHTTPClient.shared.isDoHPreferred("blocked.example.com"))
        DoHHTTPClient.shared.markNeedsDoH("blocked.example.com")
        XCTAssertTrue(DoHHTTPClient.shared.isDoHPreferred("blocked.example.com"))
        XCTAssertTrue(DoHHTTPClient.shared.shouldUseDoHFirst(for: "blocked.example.com"))

        // Domain finder TTL must be 6 hours (21600s) and expired cache must return stale URL immediately
        XCTAssertEqual(DiziDomainFinder.cacheTTL, 21600, accuracy: 0.1)
        let staleTimestamp = Date().timeIntervalSince1970 - 30000
        DiziDomainFinder.seedCacheForTesting(url: "https://dizi91.life/", timestamp: staleTimestamp)

        let finder = DiziDomainFinder()
        let start = CFAbsoluteTimeGetCurrent()
        let resolved = finder.resolveLatestURL()
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertEqual(resolved, "https://dizi91.life/")
        XCTAssertLessThan(elapsed, 0.25, "Expired memCache must return stale URL immediately without blocking search")
    }

    // MARK: Test 7 — Numeric & Named HTML Entity Decoding
    func test7_HTMLNumericAndNamedEntityDecode() throws {
        XCTAssertEqual(htmlUnescapeBasic("Çağrı&#039;yla"), "Çağrı'yla")
        XCTAssertEqual(htmlUnescapeBasic("Bölüm &#x27;Özel&#x27; &amp; &quot;Final&quot;"), "Bölüm 'Özel' & \"Final\"")
        XCTAssertEqual(htmlUnescapeBasic("Test &#8217;2026&#8217; &ndash; &lt;HD&gt;"), "Test ’2026’ – <HD>")
        XCTAssertEqual(htmlUnescapeBasic("Düz Başlık"), "Düz Başlık")
    }
}

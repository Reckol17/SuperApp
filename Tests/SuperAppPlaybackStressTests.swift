import XCTest
import AVFoundation
import CoreVideo
import Network
import UniformTypeIdentifiers
@testable import SuperApp

// MARK: - Temporary Local Upstream HTTP Server (NWListener)

private final class TestUpstreamHTTPServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.reckol17.superapp.test.upstream")
    private let lock = NSLock()
    private var routes: [String: (contentType: String, data: Data, requiredHeaders: [String: String])] = [:]
    private(set) var port: UInt16 = 0

    func setRoute(_ path: String, contentType: String, data: Data, requiredHeaders: [String: String] = [:]) {
        lock.lock()
        routes[path] = (contentType, data, requiredHeaders)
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

        var reqHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                reqHeaders[k] = v
            }
        }
        let rangeHeader = reqHeaders["range"]

        lock.lock()
        let entry = routes[path]
        lock.unlock()

        guard let item = entry else {
            let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        for (reqKey, expectedVal) in item.requiredHeaders {
            let actual = reqHeaders[reqKey.lowercased()] ?? ""
            if !actual.contains(expectedVal) {
                let resp = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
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

// MARK: - Valid Test MP4 & HLS fMP4 Generator (AVAssetWriter)

private final class HLSFragmentCollector: NSObject, AVAssetWriterDelegate {
    private let lock = NSLock()
    private(set) var initSegment = Data()
    private(set) var mediaSegments: [Data] = []

    func assetWriter(
        _ writer: AVAssetWriter,
        didOutputSegmentData segmentData: Data,
        segmentType: AVAssetSegmentType,
        segmentReport: AVAssetSegmentReport?
    ) {
        lock.lock()
        switch segmentType {
        case .initialization:
            initSegment = segmentData
        case .separable:
            mediaSegments.append(segmentData)
        @unknown default:
            break
        }
        lock.unlock()
    }
}

private enum TestMediaFactory {
    static func generateHLSFMP4Segments(durationSeconds: Double = 2.4, fps: Int32 = 15) throws -> (initSegment: Data, mediaSegments: [Data]) {
        let width = 128
        let height = 128
        let collector = HLSFragmentCollector()
        let contentType = UTType(AVFileType.mp4.rawValue) ?? .mpeg4Movie
        let writer = AVAssetWriter(contentType: contentType)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 1.0, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero
        writer.delegate = collector

        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoMaxKeyFrameIntervalKey: Int(fps),
                AVVideoMaxKeyFrameIntervalDurationKey: 1.0
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        XCTAssertTrue(writer.canAdd(input), "HLS AVAssetWriter cannot add video input")
        writer.add(input)
        XCTAssertTrue(writer.startWriting(), "HLS AVAssetWriter startWriting failed: \(writer.error?.localizedDescription ?? "unknown")")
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
                throw NSError(domain: "TestMediaFactory", code: -10, userInfo: [NSLocalizedDescriptionKey: "Failed to create HLS CVPixelBuffer"])
            }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
                memset(base, Int32((frame * 13) % 255), bytesPerRow * height)
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            let pts = CMTime(value: CMTimeValue(frame), timescale: fps)
            XCTAssertTrue(adaptor.append(pb, withPresentationTime: pts), "Failed appending HLS frame \(frame)")
        }

        input.markAsFinished()
        let finishSem = DispatchSemaphore(value: 0)
        writer.finishWriting {
            finishSem.signal()
        }
        _ = finishSem.wait(timeout: .now() + 10)
        if writer.status != .completed {
            throw writer.error ?? NSError(domain: "TestMediaFactory", code: -11, userInfo: [NSLocalizedDescriptionKey: "HLS AVAssetWriter status \(writer.status.rawValue)"])
        }
        guard !collector.initSegment.isEmpty, !collector.mediaSegments.isEmpty else {
            throw NSError(domain: "TestMediaFactory", code: -12, userInfo: [NSLocalizedDescriptionKey: "HLS segments empty"])
        }
        return (collector.initSegment, collector.mediaSegments)
    }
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
        KickLocalProxyServer.shared.allowLoopbackUpstream = true
        sampleMP4Data = try TestMediaFactory.generateTestMP4Data(durationSeconds: 2.0, fps: 15)
        XCTAssertGreaterThan(sampleMP4Data.count, 1024, "Generated MP4 must be non-trivial")

        upstream = TestUpstreamHTTPServer()
        upstream.setRoute("/video.mp4", contentType: "video/mp4", data: sampleMP4Data)
        // Fake TS segment disguised as image/jpeg (mirrors real HDFilmKedisi CDN behavior)
        let fakeSegment = Data((0..<8192).map { UInt8($0 & 0xFF) })
        upstream.setRoute("/seg0.jpg", contentType: "image/jpeg", data: fakeSegment)
        upstream.setRoute("/kick_seg0.ts", contentType: "application/octet-stream", data: fakeSegment)
        try upstream.start()
    }

    override func tearDownWithError() throws {
        upstream?.stop()
        upstream = nil
        LocalProxyServer.shared.allowLoopbackUpstream = false
        LocalProxyServer.shared.shutdownAndCleanup()
        KickLocalProxyServer.shared.allowLoopbackUpstream = false
        KickIzleModule.shutdown()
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

    // MARK: - KickIzle Mandatory Stress Tests (Tests 8–11)

    // MARK: Test 8 — KickIzle API/JSON/HLS Parser & Error/Timeout Handling
    func test8_KickIzleAPIJSONHLSParserAndErrorHandling() throws {
        // 1) Channel Info JSON parse
        let chJSON = """
        {
          "id": 24783370,
          "slug": "hype",
          "followers_count": 597031,
          "user": {"username": "Hype", "profile_pic": "https://kick.com/hype.jpg"}
        }
        """
        let ch = KickService.parseChannelInfo(data: Data(chJSON.utf8))
        XCTAssertNotNil(ch)
        XCTAssertEqual(ch?.id, 24783370)
        XCTAssertEqual(ch?.username, "Hype")
        XCTAssertEqual(ch?.followersCount, 597031)

        // 2) VOD v1 JSON parse
        let vodJSON = """
        {
          "data": [{
            "id": "01a2a494-a618-763c-ac8d-8ed668f673f7",
            "title": "Test Yayını",
            "duration": 7200,
            "viewer_count": 12500,
            "start_time": "2026-12-23T20:25:35Z",
            "thumbnail": {"src": "https://web.kick.com/thumb.jpg"},
            "category": {"name": "Knight Online"},
            "channel": {"slug": "hype"},
            "recording_url": ""
          }]
        }
        """
        let vods = KickService.parseV1ChannelVideos(data: Data(vodJSON.utf8))
        XCTAssertEqual(vods.count, 1)
        XCTAssertEqual(vods[0].uuid, "01a2a494-a618-763c-ac8d-8ed668f673f7")
        XCTAssertEqual(vods[0].durationSec, 7200)
        XCTAssertEqual(vods[0].category, "Knight Online")

        // 3) HTML m3u8 extraction + Master playlist variant parsing & quality selection
        let html = #"{"source":"https:\/\/stream.kick.com\/abc\/media\/hls\/master.m3u8"}"#
        let extractedM3U8 = KickHLSParser.extractM3U8FromHTML(html)
        XCTAssertEqual(extractedM3U8, "https://stream.kick.com/abc/media/hls/master.m3u8")

        let masterText = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080,VIDEO="1080p60"
        1080p60/playlist.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720,VIDEO="720p60"
        720p60/playlist.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=852x480,VIDEO="480p"
        480p/playlist.m3u8
        """
        let variants = KickHLSParser.parseMasterM3U8(masterText, baseURL: "https://stream.kick.com/abc/media/hls/master.m3u8")
        XCTAssertEqual(variants.count, 3)
        XCTAssertEqual(variants[0].label, "1080p60")
        XCTAssertEqual(variants[0].url, "https://stream.kick.com/abc/media/hls/1080p60/playlist.m3u8")
        XCTAssertEqual(KickHLSParser.chooseVariant(from: variants, preferredQuality: "720p60")?.label, "720p60")
        XCTAssertEqual(KickHLSParser.chooseVariant(from: variants, preferredQuality: "auto")?.label, "1080p60")

        // 4) Error & stale-session protection in KickPlayerViewModel
        let timeoutErr = KickServiceError.timeout("1/3 Kanal/API")
        XCTAssertTrue(timeoutErr.localizedDescription.contains("15 sn"))

        let vm = KickPlayerViewModel()
        let badStream = KickStreamResult(
            uuid: "invalid",
            channelSlug: "hype",
            title: "Invalid",
            masterURL: "",
            proxyURL: URL(string: "http://127.0.0.1:9999/missing/master.m3u8")!,
            sessionID: "missing",
            variants: [],
            chosenLabel: "1080p60",
            meta: [:]
        )
        vm.load(stream: badStream)
        XCTAssertNotNil(vm.errorMessage, "Missing proxy session must fail immediately instead of hanging")
        XCTAssertFalse(vm.isBuffering, "Failed stream must not remain in buffering state")
        vm.stop()
    }

    // MARK: Helper — Verify Real AVPlayer Playback Through KickLocalProxyServer
    private func verifyKickRealAVPlayerPlayback(label: String) throws -> (AVPlayer, AVPlayerItem) {
        let proxy = KickLocalProxyServer.shared
        XCTAssertTrue(proxy.ensureRunning(), "\(label): KickLocalProxyServer must be running")

        let upstreamMP4 = "http://127.0.0.1:\(upstream.port)/video.mp4"
        let proxiedURL = URL(string: proxy.proxySegmentURL(for: upstreamMP4, route: "seg.mp4"))!

        let item = AVPlayerItem(url: proxiedURL)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true

        let readyExp = expectation(description: "\(label): Kick AVPlayerItem readyToPlay")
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

    // MARK: Test 9 — KickIzle Proxy HLS Rewrite + Real AVPlayer Playback
    func test9_KickIzleRealAVPlayerPlaybackThroughProxy() throws {
        let proxy = KickLocalProxyServer.shared
        XCTAssertTrue(proxy.ensureRunning())

        // Verify HLS master -> variant -> segment rewrite + 206 Range + octet-stream -> video/mp2t
        let variantPlaylist = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:2.0,\n/kick_seg0.ts\n#EXT-X-ENDLIST\n"
        upstream.setRoute("/variant.m3u8", contentType: "application/vnd.apple.mpegurl", data: Data(variantPlaylist.utf8))
        let variant = KickVariant(
            label: "1080p60",
            resolution: "1920x1080",
            height: 1080,
            bandwidth: 6_000_000,
            url: "http://127.0.0.1:\(upstream.port)/variant.m3u8"
        )
        let sid = proxy.registerSession(variants: [variant], chosen: variant)
        let masterURL = try XCTUnwrap(proxy.masterURL(for: sid))

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        let session = URLSession(configuration: cfg)

        let mExp = expectation(description: "Kick master.m3u8 200")
        var masterBody = ""
        session.dataTask(with: masterURL) { data, resp, err in
            XCTAssertNil(err)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
            masterBody = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            mExp.fulfill()
        }.resume()
        wait(for: [mExp], timeout: 6)
        XCTAssertTrue(masterBody.contains("/\(sid)/variant.m3u8"))

        let vURL = URL(string: "http://127.0.0.1:\(proxy.port)/\(sid)/variant.m3u8")!
        let vExp = expectation(description: "Kick variant.m3u8 200")
        var segLine = ""
        session.dataTask(with: vURL) { data, resp, err in
            XCTAssertNil(err)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
            let txt = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            segLine = txt.components(separatedBy: .newlines).first(where: { $0.hasPrefix("http://127.0.0.1:") }) ?? ""
            vExp.fulfill()
        }.resume()
        wait(for: [vExp], timeout: 6)
        XCTAssertTrue(segLine.contains("/seg?u="))

        var segReq = URLRequest(url: try XCTUnwrap(URL(string: segLine)))
        segReq.setValue("bytes=0-511", forHTTPHeaderField: "Range")
        let sExp = expectation(description: "Kick seg 206 + video/mp2t")
        session.dataTask(with: segReq) { data, resp, err in
            XCTAssertNil(err)
            let http = resp as? HTTPURLResponse
            XCTAssertEqual(http?.statusCode, 206)
            XCTAssertEqual(http?.value(forHTTPHeaderField: "Content-Type")?.lowercased(), "video/mp2t")
            XCTAssertEqual(data?.count, 512)
            sExp.fulfill()
        }.resume()
        wait(for: [sExp], timeout: 6)

        // Real AVPlayer playback through KickLocalProxyServer
        let (player, _) = try verifyKickRealAVPlayerPlayback(label: "Test9-KickAVPlayer")
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: Test 10 — KickIzle 10x Portrait <-> Landscape Stress Without Playback Reset
    func test10_KickIzleOrientationStressDuringPlayback() throws {
        let (player, item) = try verifyKickRealAVPlayerPlayback(label: "Test10-KickRotate")
        let initialPort = KickLocalProxyServer.shared.port
        let initialPlayerID = ObjectIdentifier(player)

        for step in 1...10 {
            if step % 2 == 1 {
                OrientationManager.shared.lockLandscapeRight()
            } else {
                OrientationManager.shared.lockPortrait()
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertTrue(KickLocalProxyServer.shared.isRunning, "Step \(step): KickLocalProxyServer must remain running")
            XCTAssertEqual(KickLocalProxyServer.shared.port, initialPort, "Step \(step): KickLocalProxyServer port must remain stable")
            XCTAssertEqual(ObjectIdentifier(player), initialPlayerID, "Step \(step): AVPlayer identity must not reset")
            XCTAssertTrue(player.currentItem === item, "Step \(step): AVPlayerItem must remain attached")
            XCTAssertNil(player.error, "Step \(step): player.error must remain nil")
            XCTAssertNil(item.error, "Step \(step): item.error must remain nil")
        }

        OrientationManager.shared.lockPortrait()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: Test 11 — KickIzle Exit Cleanup, Re-Entry Playback & FilmIzle <-> KickIzle Isolation
    func test11_KickIzleExitCleanupReentryAndFilmIzleIsolation() throws {
        // Verify AppRegistry registers both modules with proper asset icons
        let ids = AppRegistry.modules.map(\.id)
        XCTAssertTrue(ids.contains("filmizle"))
        XCTAssertTrue(ids.contains("kickizle"))
        XCTAssertEqual(AppRegistry.modules.first(where: { $0.id == "kickizle" })?.assetImage, "KickIzleIcon")
        XCTAssertEqual(AppRegistry.modules.first(where: { $0.id == "filmizle" })?.assetImage, "FilmIzleIcon")

        // Launch KickIzle and verify proxy + cloud sync + tmp file creation
        SuperAppResourceCleaner.cancelPendingCleanup()
        KickIzleModule.bootstrapIfNeeded()
        XCTAssertTrue(KickLocalProxyServer.shared.isRunning)
        XCTAssertTrue(KickCloudSyncService.shared.isRunning)

        let kickTmp = KickLocalProxyServer.shared.rootDir.appendingPathComponent("kick_stale.txt")
        try Data("kick-stale".utf8).write(to: kickTmp)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kickTmp.path))

        // Exit KickIzle: proxy, cloud sync, and tmp must all clean up
        KickIzleModule.shutdown()
        SuperAppResourceCleaner.purgeTemporaryFilesAndCaches()

        let cleanupWait = expectation(description: "KickIzle cleanup")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { cleanupWait.fulfill() }
        wait(for: [cleanupWait], timeout: 3)

        XCTAssertFalse(KickLocalProxyServer.shared.isRunning, "Kick proxy must stop on exit")
        XCTAssertEqual(KickLocalProxyServer.shared.port, 0, "Kick proxy port must reset to 0 on exit")
        XCTAssertFalse(KickCloudSyncService.shared.isRunning, "KickCloudSyncService must stop on exit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: kickTmp.path), "Kick tmp files must be deleted on exit")

        // Re-enter KickIzle and play cleanly
        SuperAppResourceCleaner.cancelPendingCleanup()
        KickIzleModule.bootstrapIfNeeded()
        let (kickPlayer, _) = try verifyKickRealAVPlayerPlayback(label: "Test11-KickReentry")
        kickPlayer.pause()
        kickPlayer.replaceCurrentItem(with: nil)

        // FilmIzle <-> KickIzle isolation: distinct ports, independent shutdowns
        FilmIzleModule.bootstrapIfNeeded()
        XCTAssertTrue(LocalProxyServer.shared.isRunning)
        XCTAssertTrue(KickLocalProxyServer.shared.isRunning)
        XCTAssertNotEqual(
            LocalProxyServer.shared.port,
            KickLocalProxyServer.shared.port,
            "FilmIzle and KickIzle proxies must never collide on the same port"
        )

        KickIzleModule.shutdown()
        XCTAssertFalse(KickLocalProxyServer.shared.isRunning)
        XCTAssertTrue(LocalProxyServer.shared.isRunning, "Shutting down KickIzle must not disturb FilmIzle proxy")

        let (filmPlayer, _) = try verifyRealAVPlayerPlayback(label: "Test11-FilmAfterKickExit")
        filmPlayer.pause()
        filmPlayer.replaceCurrentItem(with: nil)

        FilmIzleModule.shutdown()
        XCTAssertFalse(LocalProxyServer.shared.isRunning)
    }

    // MARK: Helper — Stage DDiziBOX-Style HLS + Subtitle + Strict Header/Cookie Upstream & Verify PlayerViewModel
    private func stageHLSStreamOnUpstream(
        prefix: String,
        referer: String,
        cookie: String,
        includeSubtitle: Bool,
        fmp4: (initSegment: Data, mediaSegments: [Data])
    ) -> (masterPlaylist: String, baseURL: String, tracks: [[String: Any]]) {
        let baseURL = "http://127.0.0.1:\(upstream.port)"
        let segAuthHeaders = ["referer": referer, "cookie": cookie]

        upstream.setRoute(
            "/\(prefix)_init.mp4",
            contentType: "video/mp4",
            data: fmp4.initSegment,
            requiredHeaders: segAuthHeaders
        )
        var variantLines = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:2",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-MAP:URI=\"/\(prefix)_init.mp4\""
        ]
        for (idx, segData) in fmp4.mediaSegments.enumerated() {
            let segPath = "/\(prefix)_seg\(idx).m4s"
            upstream.setRoute(
                segPath,
                contentType: "video/iso.segment",
                data: segData,
                requiredHeaders: segAuthHeaders
            )
            variantLines.append("#EXTINF:1.000,")
            variantLines.append(segPath)
        }
        variantLines.append("#EXT-X-ENDLIST")
        let variantText = variantLines.joined(separator: "\n") + "\n"
        upstream.setRoute(
            "/\(prefix)_variant.m3u8",
            contentType: "application/vnd.apple.mpegurl",
            data: Data(variantText.utf8),
            requiredHeaders: ["referer": referer]
        )

        var tracks: [[String: Any]] = []
        if includeSubtitle {
            let srtText = "1\n00:00:00,100 --> 00:00:02,000\n<font color=\"#ffff00\">Merhaba DDiziBOX</font>\n\n"
            upstream.setRoute(
                "/\(prefix)_sub.srt",
                contentType: "application/x-subrip",
                data: Data(srtText.utf8),
                requiredHeaders: ["referer": referer]
            )
            tracks.append([
                "url": "\(baseURL)/\(prefix)_sub.srt",
                "label": "Türkçe Altyazı",
                "lang": "tr",
                "default": true
            ])
        }

        let master = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=2800000,AVERAGE-BANDWIDTH=2400000,RESOLUTION=1280x720
        /\(prefix)_variant.m3u8
        """
        return (master, "\(baseURL)/\(prefix)_master.m3u8", tracks)
    }

    private func verifyPlayerViewModelAdvances(vm: PlayerViewModel, stream: MovieStreamResult, label: String) {
        vm.player.isMuted = true
        vm.load(stream: stream, meta: ["title": stream.title, "watch_key": stream.watchKey], hasNext: false)

        let advanceExp = expectation(description: "\(label): readyToPlay & currentTime > 0.2s & isBuffering == false")
        var fulfilled = false
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        timer.setEventHandler {
            if let err = vm.errorMessage {
                if !fulfilled {
                    fulfilled = true
                    XCTFail("\(label): PlayerViewModel failed with error: \(err)")
                    advanceExp.fulfill()
                }
                return
            }
            let statusOK = (vm.player.currentItem?.status == .readyToPlay)
            let timeOK = CMTimeGetSeconds(vm.player.currentTime()) > 0.2
            if statusOK && timeOK && !vm.isBuffering && !fulfilled {
                fulfilled = true
                advanceExp.fulfill()
            }
        }
        timer.resume()
        wait(for: [advanceExp], timeout: 14)
        timer.cancel()

        XCTAssertNil(vm.errorMessage, "\(label): errorMessage must be nil")
        XCTAssertFalse(vm.isBuffering, "\(label): loading overlay (isBuffering) must clear once playing")
        XCTAssertEqual(vm.player.currentItem?.status, .readyToPlay, "\(label): AVPlayerItem must be readyToPlay")
        XCTAssertGreaterThan(CMTimeGetSeconds(vm.player.currentTime()), 0.2, "\(label): currentTime must advance > 0.2s")
    }

    // MARK: Test 12 — Cold-Start First-Click DDiziBOX Proxy + Subtitle + Referer/Cookie Playback
    func test12_ColdStartFirstClickDDiziBOXProxySubtitleHeaderPlayback() throws {
        let proxy = LocalProxyServer.shared
        // Force 100% cold start: proxy completely shut down, port 0, tmp cleared, no prior warm source
        FilmIzleModule.shutdown()
        proxy.shutdownAndCleanup()
        proxy.allowLoopbackUpstream = true
        XCTAssertFalse(proxy.isRunning, "Cold start precondition: proxy must be completely stopped")
        XCTAssertEqual(proxy.port, 0, "Cold start precondition: proxy port must be 0")

        let fmp4 = try TestMediaFactory.generateHLSFMP4Segments(durationSeconds: 2.4, fps: 15)
        let ddReferer = "https://pilavyerplay.top/assets/js/s.php?s=cold_ddizibox"
        let ddCookie = "dd_session=cold_first_click_ok"
        let staged = stageHLSStreamOnUpstream(
            prefix: "cold_dd",
            referer: ddReferer,
            cookie: ddCookie,
            includeSubtitle: true,
            fmp4: fmp4
        )

        // Build DDiziBOX bundle while proxy was initially cold
        let extractor = StreamExtractor()
        let stream = try extractor.buildHLSBundle(
            validMaster: staged.masterPlaylist,
            masterBaseURL: staged.baseURL,
            embedReferer: ddReferer,
            cookieHeader: ddCookie,
            slug: "dizi_gibi_sezon-1_bolum-1",
            title: "Gibi 1. Sezon 1. Bölüm",
            sourceLabel: "DDiziBOX",
            initialTracks: staged.tracks,
            pageURLString: "https://ddizibox.live/dizi/gibi/sezon-1/bolum-1",
            proxy: proxy,
            forceProxy: true
        )

        XCTAssertTrue(proxy.isRunning, "Cold start: buildHLSBundle must bring LocalProxyServer to running state")
        XCTAssertGreaterThan(proxy.port, 0, "Cold start: LocalProxyServer port must be bound")
        XCTAssertTrue(proxy.hasUpstreamAuth(for: stream.sessionID), "Session referer/cookie must be atomically registered")
        XCTAssertEqual(stream.subtitleCount, 1, "DDiziBOX '1 altyazı' SRT->WebVTT track must be bundled")

        // Simulate exact SourcePickerSheet -> sheet dismissal -> first CinemaPlayerView presentation flow
        let coordinator = PlaybackCoordinator()
        let probed = ProbedSource(
            url: "https://ddizibox.live/dizi/gibi/sezon-1/bolum-1",
            source: "DDiziBOX",
            resolution: stream.resolutionLabel,
            width: 1280,
            height: 720,
            bitrateKbps: 2400,
            subtitles: stream.subtitleCount,
            healthy: true,
            error: "",
            streamResult: stream
        )
        coordinator.registerProbedSources([probed])
        coordinator.play(
            urls: [probed.url, "https://dizipalorjinal35.com/bolumler/gibi-s1b1"],
            title: stream.title,
            meta: ["title": stream.title, "watch_key": stream.watchKey]
        )
        XCTAssertNotNil(coordinator.sourceRequest, "Multi-source play must open SourcePickerSheet")
        XCTAssertNil(coordinator.activePlayback, "Player must not collide before source is picked")

        coordinator.selectFromSourcePicker(probed, meta: ["title": stream.title, "watch_key": stream.watchKey], hasNext: false, onNext: nil)
        XCTAssertNil(coordinator.sourceRequest, "Picking source must dismiss sheet first")
        XCTAssertNil(coordinator.activePlayback, "fullScreenCover must wait for sheet onDismiss to avoid UIKit collision")

        coordinator.handleSourceSheetDismissed()
        let active = try XCTUnwrap(coordinator.activePlayback, "activePlayback must be presented right after sheet dismissal")

        let vm = PlayerViewModel()
        verifyPlayerViewModelAdvances(vm: vm, stream: active.stream, label: "Test12-ColdStartFirstClick")
        vm.stop()
        XCTAssertFalse(vm.isBuffering, "After stop(), isBuffering must be false")
    }

    // MARK: Test 13 — Source A -> Close -> Source B -> Close -> Source A Cycle + DoH/Gzip & 4-Source Merge
    func test13_SourceSwitchingCycleAndDoHFourSourceCatalogMerge() throws {
        let proxy = LocalProxyServer.shared
        proxy.shutdownAndCleanup()
        proxy.allowLoopbackUpstream = true

        // Part 1: Source A (DDiziBOX + subtitle) -> Close -> Source B (DiziPAL Orj) -> Close -> Source A again
        let fmp4 = try TestMediaFactory.generateHLSFMP4Segments(durationSeconds: 2.4, fps: 15)
        let stagedA = stageHLSStreamOnUpstream(
            prefix: "switch_a",
            referer: "https://pilavyerplay.top/assets/js/s.php?s=srcA",
            cookie: "auth_a=111",
            includeSubtitle: true,
            fmp4: fmp4
        )
        let stagedB = stageHLSStreamOnUpstream(
            prefix: "switch_b",
            referer: "https://streamcorecdn.com/dizi/115678/1/1",
            cookie: "auth_b=222",
            includeSubtitle: false,
            fmp4: fmp4
        )

        let extractor = StreamExtractor()
        let streamA = try extractor.buildHLSBundle(
            validMaster: stagedA.masterPlaylist,
            masterBaseURL: stagedA.baseURL,
            embedReferer: "https://pilavyerplay.top/assets/js/s.php?s=srcA",
            cookieHeader: "auth_a=111",
            slug: "gibi_a",
            title: "Gibi A",
            sourceLabel: "DDiziBOX",
            initialTracks: stagedA.tracks,
            pageURLString: "https://ddizibox.live/dizi/gibi/sezon-1/bolum-1",
            proxy: proxy,
            forceProxy: true
        )
        let streamB = try extractor.buildHLSBundle(
            validMaster: stagedB.masterPlaylist,
            masterBaseURL: stagedB.baseURL,
            embedReferer: "https://streamcorecdn.com/dizi/115678/1/1",
            cookieHeader: "auth_b=222",
            slug: "gibi_b",
            title: "Gibi B",
            sourceLabel: "DiziPAL Orj",
            initialTracks: stagedB.tracks,
            pageURLString: "https://dizipalorjinal35.com/bolumler/gibi-s1b1",
            proxy: proxy,
            forceProxy: true
        )

        let probedA = ProbedSource(
            url: "https://ddizibox.live/dizi/gibi/sezon-1/bolum-1",
            source: "DDiziBOX", resolution: "1280×720", width: 1280, height: 720,
            bitrateKbps: 2800, subtitles: 1, healthy: true, error: "", streamResult: streamA
        )
        let probedB = ProbedSource(
            url: "https://dizipalorjinal35.com/bolumler/gibi-s1b1",
            source: "DiziPAL Orj", resolution: "1280×720", width: 1280, height: 720,
            bitrateKbps: 2000, subtitles: 0, healthy: true, error: "", streamResult: streamB
        )

        let coordinator = PlaybackCoordinator()
        coordinator.registerProbedSources([probedA, probedB])

        for (stepIdx, target) in [(1, probedA), (2, probedB), (3, probedA)] {
            coordinator.launchPreProbed(target, meta: ["title": target.source], hasNext: false, onNext: nil)
            let active = try XCTUnwrap(coordinator.activePlayback, "Step \(stepIdx) (\(target.source)) must activate")
            let vm = PlayerViewModel()
            verifyPlayerViewModelAdvances(vm: vm, stream: active.stream, label: "Test13-Step\(stepIdx)-\(target.source)")
            vm.stop()
            coordinator.activePlayback = nil
            XCTAssertFalse(vm.isBuffering, "Step \(stepIdx): closing player must not leave isBuffering true")
        }

        // Part 2: DoH chunked + deflate HTTP parser & 4-source Catalog/Episode merging (Dizi.life + DDiziBOX + DiziPAL Orj + HDFilmKedisi)
        let plainBody = Data("<html><body><h1>Gibi</h1><a href=\"/dizi/gibi/sezon/1/bolum/1\">1. Bölüm</a></body></html>".utf8)
        let deflated = Data(referencing: try (plainBody as NSData).compressed(using: .zlib))
        let hexLen = String(deflated.count, radix: 16)
        var rawHTTP = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nTransfer-Encoding: chunked\r\nContent-Encoding: deflate\r\nSet-Cookie: cf_test=1; Path=/\r\n\r\n\(hexLen)\r\n".utf8)
        rawHTTP.append(deflated)
        rawHTTP.append(Data("\r\n0\r\n\r\n".utf8))

        let parsedResp = try XCTUnwrap(DoHHTTPClient.shared.parseRawHTTPResponse(rawHTTP, requestMethod: "GET"))
        XCTAssertEqual(parsedResp.statusCode, 200)
        XCTAssertEqual(parsedResp.body, plainBody, "DoH HTTP parser must decode chunked + compressed payload")
        XCTAssertTrue((parsedResp.headers["set-cookie"] ?? "").contains("cf_test=1"))

        let catalog = CatalogService.shared
        let dlCards = catalog.parseCards(
            #"<a href="https://dizi91.life/dizi/gibi"><img src="/g.jpg" alt="Gibi"><span>Gibi Dizi 2021 · star 8.6 chevron_right</span></a>"#,
            domainURL: "https://dizi91.life/",
            searchOnly: true
        )
        let ddCards = catalog.parseCards(
            #"<a href="https://ddizibox.live/dizi/gibi"><img src="/g2.jpg" alt="Gibi Dizi izle"><span>Dizi HD 8.6 Gibi 2021</span></a>"#,
            domainURL: "https://ddizibox.live/",
            searchOnly: false
        )
        let dpoCards: [[String: Any]] = [[
            "title": "Gibi",
            "url": "https://dizipalorjinal35.com/diziler/gibi",
            "poster": "https://dizipalorjinal35.com/p.webp",
            "kind": "dizi",
            "meta": "2021 · DiziPAL Orj"
        ]]
        let mergedSeries = catalog.mergeCatalogItems(dlCards + ddCards + dpoCards)
        XCTAssertEqual(mergedSeries.count, 1, "Dizi.life, DDiziBOX, and DiziPAL Orj must merge into a single Gibi card")
        XCTAssertEqual(Set(mergedSeries[0].sources), Set(["Dizi.life", "DDiziBOX", "DiziPAL Orj"]))

        let dlSeries = try XCTUnwrap(catalog.parseSeriesHTML(
            String(data: plainBody, encoding: .utf8) ?? "",
            seriesURL: "https://dizi91.life/dizi/gibi"
        ))
        let ddSeries = try XCTUnwrap(catalog.parseSeriesHTML(
            #"<h1>Gibi</h1><a href="/dizi/gibi/sezon-1/bolum-1">1. Sezon 1. Bölüm Kokariç 1 Oca 2021</a>"#,
            seriesURL: "https://ddizibox.live/dizi/gibi"
        ))
        let dpoSeries = try XCTUnwrap(catalog.parseSeriesHTML(
            #"<h1>Gibi</h1><a href="/bolumler/gibi-s1b1">1. Bölüm</a>"#,
            seriesURL: "https://dizipalorjinal35.com/diziler/gibi"
        ))
        let mergedDetail = try XCTUnwrap(catalog.mergeSeriesDetails([dlSeries, ddSeries, dpoSeries], primaryURL: "https://dizi91.life/dizi/gibi"))
        let ep1 = try XCTUnwrap(mergedDetail.seasons[1]?.first)
        XCTAssertEqual(ep1.urls.count, 3, "Episode 1 must contain Dizi.life, DDiziBOX, and DiziPAL Orj URLs")
        XCTAssertTrue(ep1.urls.contains("https://dizi91.life/dizi/gibi/sezon/1/bolum/1"))
        XCTAssertTrue(ep1.urls.contains("https://ddizibox.live/dizi/gibi/sezon-1/bolum-1"))
        XCTAssertTrue(ep1.urls.contains("https://dizipalorjinal35.com/bolumler/gibi-s1b1"))

        // Verify all 4 movie sources (HDFilmKedisi + Dizi.life + DDiziBOX + DiziPAL Orj) merge cleanly even with '&' vs 've'
        let hfkMovie = catalog.parseHFKCards(#"<a href="/film/deadpool-wolverine"><img src="/dw.jpg" alt="Deadpool &amp; Wolverine"><span>2024</span></a>"#)
        let dlMovie = catalog.parseCards(#"<a href="/film/deadpool-wolverine"><img src="/dw.jpg" alt="Deadpool &amp; Wolverine"><span>chevron_right</span></a>"#, domainURL: "https://dizi91.life/", searchOnly: true)
        let ddMovie = catalog.parseCards(#"<a href="/film/deadpool-ve-wolverine"><img src="/dw.jpg" alt="Deadpool ve Wolverine Film izle"><span>2024</span></a>"#, domainURL: "https://ddizibox.live/", searchOnly: false)
        let dpoMovie: [[String: Any]] = [["title": "Deadpool & Wolverine (2024)", "url": "https://dizipalorjinal35.com/filmler/deadpool-wolverine", "poster": "", "kind": "film", "meta": "DiziPAL Orj"]]
        let mergedMovies = catalog.mergeCatalogItems(hfkMovie + dlMovie + ddMovie + dpoMovie)
        XCTAssertEqual(mergedMovies.count, 1, "All 4 movie sources must merge into 1 card")
        XCTAssertEqual(Set(mergedMovies[0].sources), Set(["HDFilmKedisi", "Dizi.life", "DDiziBOX", "DiziPAL Orj"]))
    }
}

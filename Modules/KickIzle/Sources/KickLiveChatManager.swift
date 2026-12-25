import Foundation

// MARK: - Live Chat WebSocket (Centrifugo) + REST Fallback Manager

final class KickLiveChatManager: ObservableObject {
    @Published private(set) var messages: [KickChatMessage] = []
    @Published private(set) var connectionStateText: String = "Bağlanıyor..."
    @Published private(set) var isConnected: Bool = false

    private let lock = NSLock()
    private var activeChannelID: Int = 0
    private var activeChatroomID: Int = 0
    private var seenIDs: Set<String> = []
    private var wsSession: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var pollTimer: DispatchSourceTimer?
    private var shutdownObserver: NSObjectProtocol?
    private var isStopped = true

    private let maxMessages = 120

    init() {
        shutdownObserver = NotificationCenter.default.addObserver(
            forName: .kickIzleForceShutdown,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.disconnect()
        }
    }

    deinit {
        if let obs = shutdownObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        disconnect()
    }

    func connect(channelID: Int, chatroomID: Int) {
        lock.lock()
        let alreadySame = (!isStopped && activeChannelID == channelID && activeChatroomID == chatroomID && channelID > 0)
        lock.unlock()
        if alreadySame { return }

        disconnect()
        guard channelID > 0 else {
            DispatchQueue.main.async {
                self.connectionStateText = "Sohbet bulunamadı"
            }
            return
        }

        lock.lock()
        isStopped = false
        activeChannelID = channelID
        activeChatroomID = chatroomID > 0 ? chatroomID : channelID
        seenIDs.removeAll()
        lock.unlock()

        DispatchQueue.main.async {
            self.messages = []
            self.isConnected = false
            self.connectionStateText = "Sohbete bağlanıyor..."
        }

        // 1) Load recent history immediately
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.fetchRESTBatch(channelID: channelID)
        }

        // 2) Establish Kick Centrifugo WebSocket
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.startCentrifugoWebSocket(channelID: channelID, chatroomID: chatroomID > 0 ? chatroomID : channelID)
        }

        // 3) Lightweight fallback poll every 4s (kept synced & deduplicated)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 4.0, repeating: 4.0)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let stopped = self.isStopped
            let cid = self.activeChannelID
            self.lock.unlock()
            if !stopped && cid > 0 {
                self.fetchRESTBatch(channelID: cid)
            }
        }
        lock.lock()
        pollTimer = timer
        lock.unlock()
        timer.resume()
    }

    func disconnect() {
        lock.lock()
        isStopped = true
        activeChannelID = 0
        activeChatroomID = 0
        let t = pollTimer
        pollTimer = nil
        let task = wsTask
        wsTask = nil
        let sess = wsSession
        wsSession = nil
        lock.unlock()

        t?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        sess?.invalidateAndCancel()

        DispatchQueue.main.async {
            self.isConnected = false
            self.connectionStateText = "Bağlantı kapalı"
        }
    }

    private func startCentrifugoWebSocket(channelID: Int, chatroomID: Int) {
        guard let conn = try? KickService.shared.fetchRealtimeChatConnection(channelID: channelID),
              let url = URL(string: conn.wsURL) else {
            DispatchQueue.main.async {
                self.connectionStateText = "Canlı sohbet (REST)"
            }
            return
        }

        lock.lock()
        if isStopped || activeChannelID != channelID {
            lock.unlock()
            return
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 12.0
        let session = URLSession(configuration: cfg)
        var req = URLRequest(url: url)
        req.setValue("https://kick.com", forHTTPHeaderField: "Origin")
        req.setValue(kKickUserAgent, forHTTPHeaderField: "User-Agent")
        let task = session.webSocketTask(with: req)
        wsSession = session
        wsTask = task
        lock.unlock()

        task.resume()

        // Send Centrifugo connect frame
        let connectCmd: [String: Any] = [
            "connect": ["token": conn.token, "name": "js"],
            "id": 1
        ]
        if let data = try? JSONSerialization.data(withJSONObject: connectCmd),
           let str = String(data: data, encoding: .utf8) {
            task.send(.string(str)) { [weak self] err in
                if err == nil {
                    // Subscribe to chatroom channel
                    let subCmd: [String: Any] = [
                        "subscribe": ["channel": "chatrooms.\(chatroomID).v2"],
                        "id": 2
                    ]
                    if let sData = try? JSONSerialization.data(withJSONObject: subCmd),
                       let sStr = String(data: sData, encoding: .utf8) {
                        task.send(.string(sStr)) { _ in }
                    }
                    DispatchQueue.main.async {
                        self?.isConnected = true
                        self?.connectionStateText = "Canlı Sohbet"
                    }
                }
            }
        }

        receiveLoop(task: task, channelID: channelID)
    }

    private func receiveLoop(task: URLSessionWebSocketTask, channelID: Int) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            self.lock.lock()
            let valid = !self.isStopped && self.activeChannelID == channelID && self.wsTask === task
            self.lock.unlock()
            guard valid else { return }

            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleIncomingText(text, task: task)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handleIncomingText(text, task: task)
                    }
                @unknown default:
                    break
                }
                self.receiveLoop(task: task, channelID: channelID)
            case .failure:
                DispatchQueue.main.async {
                    self.isConnected = false
                    self.connectionStateText = "Canlı Sohbet (REST)"
                }
            }
        }
    }

    private func handleIncomingText(_ raw: String, task: URLSessionWebSocketTask) {
        // Centrifugo can batch newline-separated JSON frames
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed == "{}" {
                // Centrifugo ping -> reply pong {}
                task.send(.string("{}")) { _ in }
                continue
            }
            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

            // Centrifugo push frame: {"push":{"pub":{"data": ...}}}
            if let push = obj["push"] as? [String: Any],
               let pub = push["pub"] as? [String: Any] {
                if let msgDict = pub["data"] as? [String: Any] {
                    if let parsed = KickService.parseSingleChatObject(msgDict) {
                        appendMessages([parsed])
                    } else if let innerDataStr = msgDict["data"] as? String,
                              let innerData = innerDataStr.data(using: .utf8),
                              let innerObj = try? JSONSerialization.jsonObject(with: innerData) as? [String: Any],
                              let parsed = KickService.parseSingleChatObject(innerObj) {
                        appendMessages([parsed])
                    }
                }
            }
        }
    }

    private func fetchRESTBatch(channelID: Int) {
        guard let fetched = try? KickService.shared.fetchRecentChatMessages(channelID: channelID), !fetched.isEmpty else {
            return
        }
        appendMessages(fetched)
        DispatchQueue.main.async {
            if !self.isConnected {
                self.connectionStateText = "Canlı Sohbet"
            }
        }
    }

    private func appendMessages(_ incoming: [KickChatMessage]) {
        var toAdd: [KickChatMessage] = []
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        for msg in incoming {
            if !seenIDs.contains(msg.id) {
                seenIDs.insert(msg.id)
                toAdd.append(msg)
            }
        }
        if seenIDs.count > 600 {
            seenIDs = Set(Array(seenIDs).suffix(300))
        }
        lock.unlock()

        guard !toAdd.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.messages.append(contentsOf: toAdd)
            if self.messages.count > self.maxMessages {
                self.messages.removeFirst(self.messages.count - self.maxMessages)
            }
        }
    }
}

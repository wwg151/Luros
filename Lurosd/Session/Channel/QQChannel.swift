import LurosCore
import LurosProtocol
import Foundation

/// QQ has its own binding, connection and conversation. Only the OpenID
/// returned by the QR binding can start a turn. Approvals stay in Luros.
actor QQChannel {
    private struct Record: Codable {
        var enabled = false
        var credential: QQBotTransport.Credential?
        var signedInAt: Date?
        var projectName: String?
        var sessionID: String?
        var temporaryID: String?
        var language: String?
    }

    private struct Turn {
        let messageID: UUID
        let replyID: String
        var sessionID: String?
        var taskID: TaskID?
        var started = false
        var text = ""
    }

    private let file: URL
    private let home: String
    private let transport = QQBotTransport()
    private let route: @Sendable (WireRequest) async -> WireReply
    private var record: Record
    private let unreadable: Bool
    private var lifecycle: Task<Void, Never>?
    private var submission: Task<Void, Never>?
    private var turnTimeout: Task<Void, Never>?
    private var deliveries: [UUID: Task<Void, Never>] = [:]
    private var socket: URLSessionWebSocketTask?
    private var generation = UUID()
    private var phase: ChannelPhase = .off
    private var qr: String?
    private var listening = false
    private var lastMessageAt: Date?
    private var turn: Turn?
    private var recentIDs: [String] = []
    private var token: (String, Date)?
    private var sequence: Int?
    private var awaitingHeartbeat = false

    init(file: URL, home: String, route: @escaping @Sendable (WireRequest) async -> WireReply) {
        self.file = file
        self.home = home
        self.route = route
        do {
            let data = try Data(contentsOf: file)
            record = try JSONDecoder().decode(Record.self, from: data)
            unreadable = false
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            record = Record()
            unreadable = false
        } catch {
            record = Record()
            unreadable = UnreadableFile.setAside(file) == nil
            phase = .failed
        }
    }

    var isHolding: Bool { lifecycle != nil || (record.enabled && record.credential != nil) }

    func state() -> ChannelState {
        ChannelState(kind: .qqClawBot, phase: phase, enabled: record.enabled, qrContent: qr,
                     account: record.credential?.appID, projectName: record.projectName,
                     approvalMode: .confirm, listening: listening, signedInAt: record.signedInAt,
                     lastMessageAt: lastMessageAt)
    }

    func resume() {
        guard lifecycle == nil, record.enabled, record.credential != nil else { return }
        start()
    }

    func signIn() throws -> ChannelState {
        if record.credential == nil {
            guard !unreadable else { throw LurosError(.internal, "Could not read QQ ClawBot settings.") }
            stop()
            start()
        } else {
            resume()
        }
        return state()
    }

    func configure(enabled: Bool?, project: String?, clearsProject: Bool, language: String?) throws -> ChannelState {
        var next = record
        if let enabled { next.enabled = enabled && record.credential != nil }
        if let language { next.language = language }
        let project = clearsProject ? nil : project ?? next.projectName
        if project != next.projectName {
            next.projectName = project
            next.sessionID = nil
            next.temporaryID = nil
        }
        try save(next)
        if enabled == false { stop() } else { resume() }
        return state()
    }

    func signOut() throws -> ChannelState {
        var next = Record()
        next.projectName = record.projectName
        next.language = record.language
        try save(next)
        stop()
        recentIDs.removeAll()
        lastMessageAt = nil
        return state()
    }

    func stop() {
        generation = UUID()
        lifecycle?.cancel()
        lifecycle = nil
        submission?.cancel()
        submission = nil
        turnTimeout?.cancel()
        turnTimeout = nil
        for delivery in deliveries.values { delivery.cancel() }
        deliveries.removeAll()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        listening = false
        phase = .off
        qr = nil
        turn = nil
        token = nil
    }

    private func save(_ next: Record) throws {
        guard !unreadable else { throw LurosError(.internal, "Could not read QQ ClawBot settings.") }
        // This is the host's 0700 state directory, not the app's shared data folder.
        do {
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
            record = next
        } catch {
            throw LurosError(.internal, "Could not save QQ ClawBot settings.")
        }
    }

    private func start() {
        phase = .starting
        let current = generation
        lifecycle = Task { await run(current) }
    }

    private func run(_ current: UUID) async {
        defer {
            if current == generation {
                lifecycle = nil
                qr = nil
                listening = false
            }
        }
        if record.credential == nil {
            do {
                try await bind(current)
            } catch {
                if current == generation {
                    phase = .failed
                }
                return
            }
        }
        guard let credential = record.credential else { return }
        var delay: UInt64 = 2
        while current == generation, !Task.isCancelled {
            do {
                phase = .starting
                try await connect(credential, generation: current)
            } catch {
                guard current == generation, !Task.isCancelled else { return }
                if listening { delay = 2 }
                listening = false
                phase = .starting
                token = nil
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                delay = min(delay * 2, 60)
            }
        }
    }

    private func bind(_ current: UUID) async throws {
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            let binding = try await transport.createBinding()
            try check(current)
            qr = binding.qr
            phase = .waitingForScan
            var expired = false
            while !expired, Date() < deadline {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                let result: QQBotTransport.Poll
                do { result = try await transport.poll(binding) }
                catch let error as URLError where error.code != .cancelled { continue }
                try check(current)
                switch result {
                case .pending: break
                case .expired:
                    qr = nil
                    expired = true
                case let .bound(credential):
                    var next = record
                    next.credential = credential
                    next.enabled = true
                    next.signedInAt = Date()
                    try save(next)
                    qr = nil
                    return
                }
            }
        }
        throw QQBotTransport.Failure.binding
    }

    private func check(_ current: UUID) throws {
        try Task.checkCancellation()
        guard current == generation else { throw CancellationError() }
    }

    private func accessToken(_ credential: QQBotTransport.Credential, generation current: UUID) async throws -> String {
        try check(current)
        if let token, token.1 > Date() { return token.0 }
        let fetched = try await transport.token(credential)
        try check(current)
        token = fetched
        return fetched.0
    }

    private func connect(_ credential: QQBotTransport.Credential, generation current: UUID) async throws {
        let token = try await accessToken(credential, generation: current)
        let connection = try await transport.gateway(token: token)
        defer { connection.cancel(with: .goingAway, reason: nil) }
        try check(current)
        socket = connection
        sequence = nil
        awaitingHeartbeat = false
        connection.resume()
        let handshake = Task {
            try await Task.sleep(nanoseconds: 20_000_000_000)
            if socket === connection, !listening { connection.cancel(with: .goingAway, reason: nil) }
        }
        defer {
            handshake.cancel()
            if socket === connection { socket = nil }
        }
        let hello = try await QQBotTransport.receive(connection)
        guard hello.op == 10, let interval = hello.d?.heartbeat_interval, (1000...120_000).contains(interval) else {
            throw QQBotTransport.Failure.response
        }
        try await QQBotTransport.sendFrame(connection, op: 2, data: [
            "token": "QQBot \(token)", "intents": 1 << 25, "shard": [0, 1],
        ])
        let heartbeat = Task {
            do {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000)
                    guard socket === connection, !awaitingHeartbeat else { break }
                    try await beat(connection)
                }
            } catch { }
            connection.cancel(with: .goingAway, reason: nil)
        }
        defer { heartbeat.cancel() }
        while !Task.isCancelled {
            let frame = try await QQBotTransport.receive(connection)
            try check(current)
            sequence = frame.s ?? sequence
            switch frame.op {
            case 0:
                if frame.t == "READY" {
                    listening = true
                    phase = .signedIn
                } else if listening, let message = frame.privateMessage(from: credential.owner) {
                    receive(id: message.id, text: message.text, generation: current)
                }
            case 1: try await beat(connection)
            case 7, 9: throw QQBotTransport.Failure.disconnected
            case 11: awaitingHeartbeat = false
            default: break
            }
        }
    }

    private func beat(_ connection: URLSessionWebSocketTask) async throws {
        awaitingHeartbeat = true
        let value: Any = sequence.map { $0 as Any } ?? NSNull()
        try await QQBotTransport.sendFrame(connection, op: 1, data: value)
    }

    private func receive(id: String, text: String, generation current: UUID) {
        guard !recentIDs.contains(id) else { return }
        recentIDs.append(id)
        if recentIDs.count > 256 { recentIDs.removeFirst() }
        lastMessageAt = Date()
        // One outstanding prompt; a second cannot change which turn a reply belongs to.
        guard turn == nil, submission == nil else {
            sendReply(line("Luros is still handling your previous message.", "Luros 仍在处理上一条消息。"), to: id)
            return
        }
        let messageID = UUID()
        turn = Turn(messageID: messageID, replyID: id)
        turnTimeout = Task {
            do {
                try await Task.sleep(nanoseconds: 240_000_000_000)
                try check(current)
                guard turn?.messageID == messageID else { return }
                submission?.cancel()
                finishTurn(line("This turn is taking longer than QQ can wait. Continue in Luros.",
                                "这轮会话已超过 QQ 回复等待时间，请在 Luros 中继续。"), to: id)
            } catch { }
        }
        submission = Task { await submit(text, messageID: messageID, generation: current) }
    }

    private func submit(_ text: String, messageID: UUID, generation current: UUID) async {
        defer { if current == generation { submission = nil } }
        do {
            let sessionID = record.sessionID ?? UUID().uuidString.lowercased()
            let project = record.projectName
            let temporaryID = project == nil ? (record.temporaryID ?? UUID().uuidString.lowercased()) : nil
            if let temporaryID {
                let folder = DataFolder(home: home)
                try folder.makeLevels(to: folder.root.appendingPathComponent("Temporary/" + temporaryID, isDirectory: true))
            }
            let prior = ChannelDirectory.storedSessions(home: home)
                .filter { $0.projectName == project }.max { $0.updatedAt < $1.updatedAt }
            let model = (record.sessionID ?? prior?.id).flatMap { ChannelDirectory.model(inSession: $0, home: home) }
            let opened: AgentOpenResponse = try await send(AgentOpenRequest(
                projectName: project, temporaryID: temporaryID, sessionID: sessionID,
                provider: model?.provider, model: model?.model, approvalMode: .confirm,
                asksBeforeScreen: true, allowsUnlock: false,
                title: AgentConversationRules.title(text), origin: ChatChannel.qq
            ))
            try check(current)
            if project == record.projectName {
                var next = record
                next.sessionID = opened.sessionID
                next.temporaryID = temporaryID
                try save(next)
            }
            turn?.sessionID = opened.sessionID
            turn?.taskID = opened.task.taskID
            _ = try await send(AgentPromptRequest(
                sessionID: opened.sessionID, text: text, messageID: messageID,
                approvalMode: .confirm, asksBeforeScreen: true, allowsUnlock: false,
                source: ChatChannel.qq
            ))
        } catch {
            guard current == generation, turn?.messageID == messageID, let failed = turn else { return }
            finishTurn(line("Luros couldn't start this turn. Check the conversation and model settings in Luros.",
                            "Luros 无法开始这轮会话，请在 Luros 中检查会话和模型设置。"), to: failed.replyID)
        }
    }

    private func send<Request: OperationRequest>(_ request: Request) async throws -> Request.Response {
        let response = try await route(WireRequest(request))
        return try JSONCoding.decode(Request.Response.self, from: response.result.get())
    }

    func relayed(sessionID: String?, taskID: TaskID, kind: String, payload: JSONValue?) {
        guard payload?["historical"]?.boolValue != true, var active = turn,
              active.sessionID == sessionID, active.taskID == taskID else { return }
        if kind == "prompt" {
            active.started = payload?["id"]?.stringValue == active.messageID.uuidString
                && payload?["source"]?.stringValue == ChatChannel.qq
            turn = active
            return
        }
        let terminal = kind == TaskEvent.stateKind
            && payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:))?.isTerminal == true
        if terminal || (active.started && kind == "finished") {
            let text = active.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let answer = text.isEmpty ? line("The turn ended without a text reply. See Luros for details.",
                                             "这轮会话没有文字回复，请在 Luros 中查看详情。") : text
            finishTurn(answer, to: active.replyID)
            return
        }
        guard active.started else { return }
        switch kind {
        case "text": active.text = String((active.text + (payload?["text"]?.stringValue ?? "")).prefix(6001))
        case "message":
            if let text = payload?["text"]?.stringValue { active.text = String(text.prefix(6001)) }
        case "approvalRequested":
            let note = line("This turn needs your input in Luros.", "这轮会话需要你在 Luros 中确认。")
            sendReply(note, to: active.replyID)
        default: break
        }
        turn = active
    }

    private func finishTurn(_ text: String, to id: String) {
        turn = nil
        turnTimeout?.cancel()
        turnTimeout = nil
        sendReply(text, to: id)
    }

    private func sendReply(_ text: String, to id: String) {
        guard deliveries.count < 8 else { return }
        let delivery = UUID()
        let current = generation
        deliveries[delivery] = Task {
            await reply(text, to: id, generation: current)
            deliveries[delivery] = nil
        }
    }

    private func reply(_ text: String, to id: String, generation current: UUID) async {
        guard current == generation, record.enabled, let credential = record.credential else { return }
        do {
            let token = try await accessToken(credential, generation: current)
            try await transport.send(text, owner: credential.owner, replyTo: id, token: token)
        } catch {
            if current == generation { NSLog("QQ ClawBot: unable to deliver a reply") }
        }
    }

    private func line(_ english: String, _ chinese: String) -> String {
        record.language?.hasPrefix("zh") == true ? chinese : english
    }
}

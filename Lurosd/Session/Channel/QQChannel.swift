import LurosCore
import LurosProtocol
import Foundation

/// QQ has its own binding and connection. Unpaired senders are opt-in and
/// get isolated temporary turns. Approvals stay in Luros.
actor QQChannel {
    private struct Record: Codable {
        var enabled = false
        var credential: QQBotTransport.Credential?
        var signedInAt: Date?
        var projectName: String?
        var sessionID: String?
        var temporaryID: String?
        var language: String?
        // Older records have no mode; keep their Strict behavior.
        var approvalMode: ApprovalMode?
        var allowsUnpairedDMs: Bool?
    }

    private var approvalMode: ApprovalMode { record.approvalMode ?? .confirm }

    private struct Turn {
        let messageID: UUID
        let replyID: String
        let sender: String
        var sessionID: String?
        var taskID: TaskID?
        var started = false
        var text = ""
    }

    private let file: URL
    private let home: String
    private let transport = QQBotTransport()
    private let route: @Sendable (WireRequest) async -> WireReply
    private let selectModel: @Sendable (String?, String?, Bool) async -> ChannelModel?
    private var record: Record
    private let unreadable: Bool
    private var lifecycle: Task<Void, Never>?
    private var submission: Task<Void, Never>?
    private var turnTimeout: Task<Void, Never>?
    private var deliveries: [UUID: Task<Void, Never>] = [:]
    private var pushDelivery: Task<ChannelSendResult, Never>?
    private var ownerInbox: (sender: String, messageID: String, expiresAt: Date)?
    private var socket: URLSessionWebSocketTask?
    private var generation = UUID()
    private var phase: ChannelPhase = .off
    private var qr: String?
    private var pairing: (command: String, expiresAt: Date)?
    private var listening = false
    private var lastMessageAt: Date?
    private var turn: Turn?
    private var recentIDs: [String] = []
    private var token: (String, Date)?
    private var sequence: Int?
    private var awaitingHeartbeat = false

    init(file: URL, home: String,
         selectModel: @escaping @Sendable (String?, String?, Bool) async -> ChannelModel?,
         route: @escaping @Sendable (WireRequest) async -> WireReply) {
        self.file = file
        self.home = home
        self.selectModel = selectModel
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
        if record.allowsUnpairedDMs != true, phase == .signedIn, let credential = record.credential, credential.owner == nil,
           (pairing?.expiresAt ?? .distantPast) <= Date() {
            pairing = ("/pair \(UUID().uuidString.lowercased())", Date().addingTimeInterval(300))
        }
        return ChannelState(kind: .qqClawBot, phase: phase, enabled: record.enabled, qrContent: qr,
                            account: record.credential?.appID, projectName: record.projectName,
                            approvalMode: approvalMode, listening: listening, signedInAt: record.signedInAt,
                            lastMessageAt: lastMessageAt, qqPairingCommand: pairing?.command,
                            qqAllowsUnpairedDMs: record.allowsUnpairedDMs == true,
                            qqOpenID: record.credential?.owner)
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

    func signIn(appID: String, secret: String) async throws -> ChannelState {
        guard !unreadable else { throw LurosError(.internal, "Could not read QQ ClawBot settings.") }
        guard record.credential == nil else { throw LurosError(.badRequest, "Sign out of QQ ClawBot first.") }
        let appID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appID.isEmpty, appID.utf8.count <= 64, appID.utf8.allSatisfy({ (48...57).contains($0) }),
              !secret.isEmpty, secret.utf8.count <= 512 else {
            throw LurosError(.badRequest, line("Enter a valid AppID and AppSecret.", "请输入有效的 AppID 和 AppSecret。"))
        }
        stop()
        let current = generation
        phase = .starting
        let credential = QQBotTransport.Credential(appID: appID, secret: secret, owner: nil)
        do {
            let fetched: (String, Date)
            do {
                fetched = try await transport.token(credential)
            } catch {
                throw LurosError(.badRequest, line("QQ authentication failed. Check your AppID, AppSecret and connection.",
                                                  "QQ 鉴权失败，请检查 AppID、AppSecret 和网络连接。"))
            }
            try check(current)
            var next = record
            next.credential = credential
            next.enabled = true
            try save(next)
            token = fetched
            resume()
            return state()
        } catch {
            guard current == generation else { return state() }
            phase = .failed
            if let error = error as? LurosError { throw error }
            throw LurosError(.internal, "QQ ClawBot sign-in was interrupted.")
        }
    }

    func configure(
        enabled: Bool?, project: String?, clearsProject: Bool, language: String?, approvalMode: ApprovalMode?,
        qqAllowsUnpairedDMs: Bool? = nil
    ) throws -> ChannelState {
        var next = record
        if let enabled { next.enabled = enabled && record.credential != nil }
        if let language { next.language = language }
        if let approvalMode { next.approvalMode = approvalMode }
        let revokesGuestAccess = record.allowsUnpairedDMs == true && qqAllowsUnpairedDMs == false
        if let qqAllowsUnpairedDMs { next.allowsUnpairedDMs = qqAllowsUnpairedDMs }
        let project = clearsProject ? nil : project ?? next.projectName
        if project != next.projectName {
            next.projectName = project
            next.sessionID = nil
            next.temporaryID = nil
        }
        try save(next)
        if qqAllowsUnpairedDMs == true {
            pairing = nil
            if phase == .signedIn { listening = true }
        }
        if enabled == false || (revokesGuestAccess && record.credential != nil) { stop() }
        if enabled != false { resume() }
        return state()
    }

    func signOut() throws -> ChannelState {
        var next = Record()
        next.projectName = record.projectName
        next.language = record.language
        next.approvalMode = record.approvalMode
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
        pushDelivery?.cancel()
        pushDelivery = nil
        ownerInbox = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        listening = false
        phase = .off
        qr = nil
        pairing = nil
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
                ownerInbox = nil
                pushDelivery?.cancel()
                pairing = nil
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
            if socket === connection, phase != .signedIn { connection.cancel(with: .goingAway, reason: nil) }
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
                    listening = record.credential?.owner != nil || record.allowsUnpairedDMs == true
                    phase = .signedIn
                } else if phase == .signedIn, let message = frame.privateMessage() {
                    if message.text.hasPrefix("/pair ") {
                        if record.credential?.owner == nil, record.allowsUnpairedDMs != true {
                            try pair(message, credential: credential)
                        }
                    } else if canReply(to: message.owner) {
                        receive(id: message.id, text: message.text, sender: message.owner, generation: current)
                    }
                }
            case 1: try await beat(connection)
            case 7, 9: throw QQBotTransport.Failure.disconnected
            case 11: awaitingHeartbeat = false
            default: break
            }
        }
    }

    private func pair(_ message: (owner: String, id: String, text: String),
                      credential: QQBotTransport.Credential) throws {
        guard let pairing, pairing.expiresAt > Date(), message.text == pairing.command else { return }
        var bound = credential
        bound.owner = message.owner
        var next = record
        next.credential = bound
        next.signedInAt = Date()
        try save(next)
        self.pairing = nil
        listening = true
        sendReply(line("QQ ClawBot paired. Send /help to see what you can do.",
                       "QQ ClawBot 已配对。发送 /help 查看使用说明。"), to: message.id, sender: message.owner)
    }

    private func beat(_ connection: URLSessionWebSocketTask) async throws {
        awaitingHeartbeat = true
        let value: Any = sequence.map { $0 as Any } ?? NSNull()
        try await QQBotTransport.sendFrame(connection, op: 1, data: value)
    }

    static func allowsDM(from sender: String, owner: String?, unpaired: Bool?) -> Bool {
        sender == owner || unpaired == true
    }

    private func canReply(to sender: String) -> Bool {
        guard record.enabled, let credential = record.credential else { return false }
        return Self.allowsDM(from: sender, owner: credential.owner, unpaired: record.allowsUnpairedDMs)
    }

    static func helpReply(to text: String, language: String?) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Some QQ keyboards insert a full-width slash or question mark.
        let command = trimmed.precomposedStringWithCompatibilityMapping
        guard case .help? = ChannelCommands.parse(command) else { return nil }
        switch language {
        case "zh-Hant":
            return "/help、/?  顯示本說明\n\n直接傳送私聊文字即可與 Luros 對話。如需核准，請在 Luros App 中處理。排程任務推播僅傳送給已配對的 QQ 帳號。"
        case let language? where language.hasPrefix("zh"):
            return "/help、/?  显示本帮助\n\n直接发送私聊文字即可与 Luros 对话。如需审批，请在 Luros App 中处理。定时任务推送只发送给已配对的 QQ 账号。"
        default:
            return "/help, /?  Show this guide\n\nSend a private text message to chat with Luros. Respond to approvals in the Luros app. Scheduled task notifications go only to the paired QQ account."
        }
    }

    private func receive(id: String, text: String, sender: String, generation current: UUID) {
        guard !recentIDs.contains(id) else { return }
        recentIDs.append(id)
        if recentIDs.count > 256 { recentIDs.removeFirst() }
        lastMessageAt = Date()
        // Guest chats may receive their own replies, never task results.
        if sender == record.credential?.owner {
            ownerInbox = (sender, id, Date().addingTimeInterval(240))
        }
        if let help = Self.helpReply(to: text, language: record.language) {
            sendReply(help, to: id, sender: sender)
            return
        }
        // One outstanding prompt; a second cannot change which turn a reply belongs to.
        guard turn == nil, submission == nil else {
            sendReply(line("Luros is busy. Try again later.", "Luros 正忙，请稍后再试。"), to: id, sender: sender)
            return
        }
        let messageID = UUID()
        turn = Turn(messageID: messageID, replyID: id, sender: sender)
        turnTimeout = Task {
            do {
                try await Task.sleep(nanoseconds: 240_000_000_000)
                try check(current)
                guard turn?.messageID == messageID else { return }
                submission?.cancel()
                finishTurn(line("This turn is taking longer than QQ can wait. Continue in Luros.",
                                "这轮会话已超过 QQ 回复等待时间，请在 Luros 中继续。"))
            } catch { }
        }
        submission = Task { await submit(text, messageID: messageID, generation: current) }
    }

    private func submit(_ text: String, messageID: UUID, generation current: UUID) async {
        defer { if current == generation { submission = nil } }
        var stage = "select model"
        do {
            guard let active = turn, active.messageID == messageID, canReply(to: active.sender) else { return }
            let isOwner = active.sender == record.credential?.owner
            let approvalMode: ApprovalMode = isOwner ? self.approvalMode : .confirm
            let savedSessionID = isOwner ? record.sessionID : nil
            let sessionID = savedSessionID ?? UUID().uuidString.lowercased()
            let project = isOwner ? record.projectName : nil
            let savedTemporaryID = isOwner ? record.temporaryID : nil
            let temporaryID = project == nil ? (savedTemporaryID ?? UUID().uuidString.lowercased()) : nil
            // The saved QQ session carries the conversation, not an automatic model override.
            let model = await selectModel(project, savedSessionID, isOwner)
            try check(current)
            guard let model else {
                guard turn?.messageID == messageID else { return }
                finishTurn(line("No signed-in model is available. Sign in to a model provider in Luros and try again.",
                                "没有可用的已登录模型。请在 Luros 登录模型提供商后重试。"))
                return
            }
            stage = "prepare workspace"
            if let temporaryID {
                let folder = DataFolder(home: home)
                try folder.makeLevels(to: folder.root.appendingPathComponent("Temporary/" + temporaryID, isDirectory: true))
            }
            stage = "open conversation"
            let opened: AgentOpenResponse = try await send(AgentOpenRequest(
                projectName: project, temporaryID: temporaryID, sessionID: sessionID,
                provider: model.provider, model: model.model, approvalMode: approvalMode,
                asksBeforeScreen: true, allowsUnlock: false,
                title: AgentConversationRules.title(text), origin: ChatChannel.qq
            ))
            try check(current)
            if isOwner, project == record.projectName {
                stage = "save conversation"
                var next = record
                next.sessionID = opened.sessionID
                next.temporaryID = temporaryID
                try save(next)
            }
            stage = "submit prompt"
            turn?.sessionID = opened.sessionID
            turn?.taskID = opened.task.taskID
            _ = try await send(AgentPromptRequest(
                sessionID: opened.sessionID, text: text, messageID: messageID,
                provider: model.provider, model: model.model,
                approvalMode: approvalMode, asksBeforeScreen: true, allowsUnlock: false,
                source: ChatChannel.qq
            ))
        } catch {
            guard current == generation, turn?.messageID == messageID else { return }
            let code = (error as? LurosError)?.code.rawValue ?? String(describing: type(of: error))
            NSLog("lurosd-session: QQ ClawBot could not %@ (%@)", stage, code)
            finishTurn(line("Luros couldn't start this turn. Check the conversation and model settings in Luros.",
                            "Luros 无法开始这轮会话，请在 Luros 中检查会话和模型设置。"))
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
            finishTurn(answer)
            return
        }
        guard active.started else { return }
        switch kind {
        case "text": active.text = String((active.text + (payload?["text"]?.stringValue ?? "")).prefix(6001))
        case "message":
            if let text = payload?["text"]?.stringValue { active.text = String(text.prefix(6001)) }
        case "approvalRequested":
            let note = line("This turn needs your input in Luros.", "这轮会话需要你在 Luros 中确认。")
            sendReply(note, to: active.replyID, sender: active.sender)
        default: break
        }
        turn = active
    }

    private func finishTurn(_ text: String) {
        guard let active = turn else { return }
        turn = nil
        turnTimeout?.cancel()
        turnTimeout = nil
        sendReply(text, to: active.replyID, sender: active.sender)
    }

    private func sendReply(_ text: String, to id: String, sender: String) {
        guard deliveries.count < 8 else { return }
        let delivery = UUID()
        let current = generation
        deliveries[delivery] = Task {
            await reply(text, to: id, sender: sender, generation: current)
            deliveries[delivery] = nil
        }
    }

    private func reply(_ text: String, to id: String, sender: String, generation current: UUID) async {
        guard current == generation, canReply(to: sender) else { return }
        do {
            try await deliver(text, to: id, sender: sender, generation: current)
        } catch {
            if current == generation { NSLog("QQ ClawBot: unable to deliver a reply") }
        }
    }

    private func deliver(_ text: String, to id: String, sender: String, generation current: UUID,
                         pushExpiresAt: Date? = nil) async throws {
        try check(current)
        guard canReply(to: sender), let credential = record.credential else { throw CancellationError() }
        let token = try await accessToken(credential, generation: current)
        try check(current)
        guard canReply(to: sender) else { throw CancellationError() }
        if let pushExpiresAt {
            guard phase == .signedIn, listening, record.credential?.owner == sender,
                  pushExpiresAt > Date(), ownerInbox?.messageID == id,
                  turn == nil, submission == nil, deliveries.isEmpty
            else { throw CancellationError() }
        }
        try await transport.send(text, owner: sender, replyTo: id, token: token)
    }

    func sendPush(_ push: ChannelSendRequest) async -> ChannelSendResult {
        guard record.enabled else {
            return .failed(line("The QQ channel is off. Enable it in Settings.", "QQ 通道未开启，请在设置中开启。"))
        }
        guard let owner = record.credential?.owner else {
            return .failed(line("Connect QQ and pair your account in Luros first.", "请先在 Luros 连接 QQ 并配对账号。"))
        }
        guard pushDelivery == nil else {
            return .failed(line("QQ is busy sending a reply or notification. Try again shortly.",
                                "QQ 正在处理回复或通知，请稍后重试。"))
        }
        let body = WeChatChannel.pushBody(title: push.title, text: push.text, content: push.content)
        guard !body.isEmpty else {
            return .failed(line("There is nothing to send.", "没有要发送的内容。"))
        }
        // One message leaves room for ordinary replies under QQ's passive-reply quota.
        let text = body.count > 1500 ? String(body.prefix(1499)) + "…" : body
        let current = generation
        // A recent private message from the paired account is the safest
        // route: a passive reply carries its msg_id. Without one — or while a
        // turn is running — the bot sends a proactive message of its own,
        // which QQ counts separately and a bot with the permission may send
        // outside the reply window. A paired OpenID is all either needs.
        let replyTo: (messageID: String, expiresAt: Date)?
        if let inbox = ownerInbox, inbox.sender == owner, inbox.expiresAt > Date() {
            replyTo = (messageID: inbox.messageID, expiresAt: inbox.expiresAt)
        } else {
            replyTo = nil
        }
        let passive = replyTo != nil && phase == .signedIn && listening
            && turn == nil && submission == nil && deliveries.isEmpty
        let delivery = Task<ChannelSendResult, Never> {
            if let replyTo, passive {
                do {
                    try await deliver(text, to: replyTo.messageID, sender: owner, generation: current,
                                      pushExpiresAt: replyTo.expiresAt)
                    return ChannelSendResult(ok: true, detail: line("Sent", "已发送"))
                } catch is CancellationError {
                    // The conversation moved on; a proactive message needs no window.
                } catch {
                    NSLog("QQ ClawBot: a passive notification failed (%@)",
                          String(describing: type(of: error)))
                }
            }
            do {
                guard let credential = record.credential else { throw CancellationError() }
                let token = try await accessToken(credential, generation: current)
                try check(current)
                let id = try await transport.sendProactive(text, owner: owner, token: token)
                return ChannelSendResult(ok: true, detail: line("Sent", "已发送"), messageID: id)
            } catch is CancellationError {
                return .failed(line("The QQ settings changed while sending. Try again.",
                                    "QQ 设置在发送过程中发生了变化，请重试。"))
            } catch let error as QQBotTransport.APIError {
                // The platform's own code and message, kept as they came: a
                // missing permission, a rate limit and an expired window read
                // differently, and a plugin shows this line as it is.
                return .failed(line("QQ refused the notification: ", "QQ 拒绝发送：") + error.detail)
            } catch {
                return .failed(line("QQ could not deliver the notification. Check the connection and try again.",
                                    "QQ 未能送达通知，请检查连接后重试。"))
            }
        }
        pushDelivery = delivery
        let result = await delivery.value
        if current == generation { pushDelivery = nil }
        return result
    }

    private func line(_ english: String, _ chinese: String) -> String {
        record.language?.hasPrefix("zh") == true ? chinese : english
    }
}

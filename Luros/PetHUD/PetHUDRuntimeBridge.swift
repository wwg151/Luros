import CAppXPC
import Foundation
import LurosCore
import LurosProtocol

/// Mirrors foreground `ChatRuntime` conversations into `pet-state.json` so the
/// pet HUD stays responsive in real time even when running without the daemon.
///
/// Streaming fires `chatsChanged()` on every batch. Each conversation's state
/// is maintained incrementally from the last event count scanned so a long
/// transcript is never re-parsed from index 0 on the main thread.
@MainActor
final class PetHUDRuntimeBridge {
    static let shared = PetHUDRuntimeBridge()

    private struct IncrementalState {
        var scannedCount: Int = 0
        var waiting: [PetHUDPendingApproval] = []
        var activeTools: [(id: String, name: String, text: String)] = []
        var stickyToolMood: PetHUDMood?
        var stickyToolTitle: String?
        var stickyToolBanner: String?
        var thinking: String = ""
        var messageText: String = ""
        var lastCompletedReply: String = ""
        var lastError: String?
        var recoveryTitle: String?
        var recoveryMarquee: String?
        var turnOpen: Bool = false
        var failed: Bool = false
        var lastEventAt: Double = 0

        var lastIsWorking: Bool = false
        var lastTitle: String = ""
        var lastProjectName: String?
        var lastSessionID: String = ""
        var cachedSnapshot: PetHUDSessionState?
    }

    private weak var runtime: ChatRuntime?
    private var projectNames: [String: String] = [:]
    private var cache: [UUID: IncrementalState] = [:]
    private var lastPublishedStates: [PetHUDSessionState]?
    private var isScheduled = false
    private var lastLook = Date.distantPast
    private let writer = DispatchQueue(label: "com.fluoxetine.luros.pethud.writer", qos: .utility)

    private init() {
        NotificationCenter.default.addObserver(
            forName: .lurosProjectsChanged,
            object: nil,
            queue: .main,
        ) { _ in
            MainActor.assumeIsolated { PetHUDRuntimeBridge.shared.reloadProjectNames() }
        }
    }

    func attach(_ runtime: ChatRuntime) {
        self.runtime = runtime
        reloadProjectNames()
        chatsChanged()
    }

    func chatsChanged() {
        guard !isScheduled else { return }
        isScheduled = true
        let delay = max(0, 0.25 - Date().timeIntervalSince(lastLook))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.isScheduled = false
            self.lastLook = Date()
            self.publish()
        }
    }

    private func reloadProjectNames() {
        Task {
            guard let projects = try? await ProjectSummary.load() else { return }
            let names = Dictionary(projects.map { ($0.name, $0.displayTitle) }) { first, _ in first }
            guard names != projectNames else { return }
            projectNames = names
            chatsChanged()
        }
    }

    private func publish() {
        guard let runtime, runtime.isReconciled else { return }
        let activeCount = runtime.records.values.count { $0.summary.isWorking }
        PetHUDController.shared.handleActiveWorkCountChanged(activeCount)

        // Prune deleted conversations so cache stays bounded.
        if cache.count > runtime.records.count {
            let liveIDs = Set(runtime.records.keys)
            cache = cache.filter { liveIDs.contains($0.key) }
        }

        let replayingIDs = Set(
            runtime.records.values
                .filter { $0.replay != nil }
                .compactMap { $0.sessionID ?? $0.summary.id.uuidString }
        )

        // Only the top 16 sessions ever reach the HUD. Pre-rank working chats
        // first, then most recently touched, so archived histories are skipped.
        let candidates = runtime.records.values
            .filter { $0.isListedInWidgets && $0.replay == nil }
            .sorted { lhs, rhs in
                if lhs.summary.isWorking != rhs.summary.isWorking {
                    return lhs.summary.isWorking
                }
                if lhs.summary.lastInteraction != rhs.summary.lastInteraction {
                    return lhs.summary.lastInteraction > rhs.summary.lastInteraction
                }
                return lhs.summary.id.uuidString < rhs.summary.id.uuidString
            }
            .prefix(24)

        let items = candidates
            .map { record -> PetHUDSessionState in
                let project = record.summary.projectName.map { projectNames[$0] ?? $0 }
                return sessionState(for: record, projectName: project)
            }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.id < rhs.id
            }
            .prefix(16)

        let states = Array(items)
        if states == lastPublishedStates, replayingIDs.isEmpty {
            return
        }
        lastPublishedStates = states

        let url = DataFolder.app.root.appendingPathComponent(PetHUDPaths.stateFileName)
        let now = Date().timeIntervalSince1970
        writer.async {
            // Merge with any newer background updates written by `lurosd-session`.
            var mergedByID = Dictionary(states.map { ($0.id, $0) }) { first, _ in first }
            // persisted-read: pet-state.json is transient live telemetry; unreadable data is simply overwritten.
            if let existingData = try? Data(contentsOf: url),
               let existing = try? JSONDecoder().decode(PetHUDStateSnapshot.self, from: existingData)
            {
                for bg in existing.sessions {
                    if replayingIDs.contains(bg.id) {
                        mergedByID[bg.id] = bg
                    } else if let local = mergedByID[bg.id] {
                        if bg.updatedAt > local.updatedAt + 0.3 {
                            mergedByID[bg.id] = bg
                        }
                    } else if bg.isWorking || bg.waitingApproval {
                        mergedByID[bg.id] = bg
                    }
                }
            }

            let snapshot = PetHUDStateSnapshot(
                updatedAt: now,
                sessions: Array(mergedByID.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(16))
            )
            guard let encoded = try? JSONEncoder().encode(snapshot) else { return }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try encoded.write(to: url, options: .atomic)
                _ = app_notify_post(PetHUDPaths.stateChangedNotification)
            } catch {
                // Ignore transient write errors
            }
        }
    }

    private func sessionState(for record: ChatRecord, projectName: String?) -> PetHUDSessionState {
        let key = record.summary.id
        let isWorking = record.summary.isWorking
        let title = String(record.summary.displayTitle.prefix(80))
        let id = record.sessionID ?? key.uuidString
        let interactionAt = record.summary.lastInteraction.timeIntervalSince1970
        let events = record.events

        var state = cache[key] ?? IncrementalState()
        var dirty = state.cachedSnapshot == nil
            || state.lastIsWorking != isWorking
            || state.lastTitle != title
            || state.lastProjectName != projectName
            || state.lastSessionID != id

        if state.scannedCount > events.count {
            // History was rewound or replaced; rebuild from the tail turns.
            state = IncrementalState()
            dirty = true
        }

        if state.scannedCount == 0, !events.isEmpty {
            let start = Self.coldScanStart(in: events)
            state.lastEventAt = interactionAt
            Self.consume(events[start...], into: &state)
            state.scannedCount = events.count
            dirty = true
        } else if state.scannedCount < events.count {
            if interactionAt > state.lastEventAt {
                state.lastEventAt = interactionAt
            }
            Self.consume(events[state.scannedCount...], into: &state)
            state.scannedCount = events.count
            dirty = true
        } else if interactionAt > state.lastEventAt {
            state.lastEventAt = interactionAt
            dirty = true
        }

        if !dirty, let cached = state.cachedSnapshot {
            return cached
        }

        let snapshot = Self.buildSnapshot(
            from: state,
            id: id,
            title: title,
            projectName: projectName,
            isWorking: isWorking
        )
        state.lastIsWorking = isWorking
        state.lastTitle = title
        state.lastProjectName = projectName
        state.lastSessionID = id
        state.cachedSnapshot = snapshot
        cache[key] = state
        return snapshot
    }

    /// Cold-start scan begins at the second-to-last `prompt` so a 50,000-event
    /// conversation still recovers the current turn and `lastCompletedReply`
    /// without parsing its entire archived history on the main thread.
    private static func coldScanStart(in events: [TaskEvent]) -> Int {
        var promptsSeen = 0
        var index = events.count - 1
        while index >= 0 {
            if events[index].kind == "prompt" {
                promptsSeen += 1
                if promptsSeen >= 2 {
                    return index
                }
            }
            index -= 1
        }
        return 0
    }

    private static func consume(_ slice: ArraySlice<TaskEvent>, into state: inout IncrementalState) {
        for event in slice {
            let payload = event.payload
            let ts = event.time.timeIntervalSince1970
            if ts > state.lastEventAt { state.lastEventAt = ts }

            switch event.kind {
            case "prompt", "steer", "messageStarted":
                state.turnOpen = true
                state.failed = false
                state.lastError = nil
                state.recoveryTitle = nil
                state.recoveryMarquee = nil
                state.thinking = ""
                state.messageText = ""
                state.activeTools.removeAll()
                state.stickyToolMood = nil
                state.stickyToolTitle = nil
                state.stickyToolBanner = nil
                state.waiting.removeAll()
            case "messageDiscarded":
                state.messageText = ""
            case "thinking":
                if let delta = payload?["text"]?.stringValue ?? payload?["delta"]?.stringValue, !delta.isEmpty {
                    state.thinking = compact(state.thinking + delta, tail: true, maxChars: 220)
                }
                state.stickyToolMood = nil
                state.stickyToolTitle = nil
                state.stickyToolBanner = nil
                state.recoveryTitle = nil
            case "text", "message":
                if let text = payload?["text"]?.stringValue ?? payload?["delta"]?.stringValue, !text.isEmpty {
                    let isDelta = (payload?["delta"]?.stringValue != nil) || event.kind == "text"
                    state.messageText = isDelta
                        ? compact(state.messageText + text, tail: true, maxChars: 220)
                        : compact(text, tail: true, maxChars: 220)
                    state.lastCompletedReply = state.messageText
                }
                state.stickyToolMood = nil
                state.stickyToolTitle = nil
                state.stickyToolBanner = nil
                state.recoveryTitle = nil
            case "toolCallPreparing":
                let tool = payload?["tool"]?.stringValue ?? ""
                if !tool.isEmpty {
                    let canonical = AgentToolName.canonical(tool)?.rawValue ?? tool
                    state.stickyToolMood = isFileEditTool(tool) ? .typing : .toolUse
                    state.stickyToolTitle = "Executing tool…"
                    state.stickyToolBanner = canonical
                }
                state.recoveryTitle = nil
            case "toolCall":
                let id = payload?["id"]?.stringValue ?? UUID().uuidString
                let tool = payload?["tool"]?.stringValue ?? "tool"
                let banner = ToolCallBanner(tool: tool, arguments: payload?["arguments"]?.stringValue, title: tool)
                let label = banner.file.map { "\(banner.reason) · \($0)" } ?? banner.reason
                state.activeTools.removeAll { $0.id == id }
                state.activeTools.append((id, tool, label))
                state.stickyToolMood = state.activeTools.count > 1 ? .waitingTool : (isFileEditTool(tool) ? .typing : .toolUse)
                state.stickyToolTitle = state.activeTools.count == 1 ? "Executing tool…" : "Executing \(state.activeTools.count) tools…"
                state.stickyToolBanner = label
                state.recoveryTitle = nil
            case "toolResult":
                let id = payload?["id"]?.stringValue
                if let id, let idx = state.activeTools.firstIndex(where: { $0.id == id }) {
                    let entry = state.activeTools.remove(at: idx)
                    let output = payload?["output"]?.stringValue ?? ""
                    if let change = ToolCallBanner.lineChange(in: output) {
                        state.stickyToolBanner = "\(entry.text) +\(change.added) -\(change.removed)"
                    } else {
                        state.stickyToolBanner = entry.text
                    }
                } else if !state.activeTools.isEmpty {
                    state.activeTools.removeLast()
                }
            case "approvalRequested":
                if payload?["approvalID"]?.stringValue != nil {
                    let parsed = PetHUDApprovalParser.parse(from: payload)
                    state.waiting.removeAll { $0.id == parsed.id }
                    state.waiting.append(parsed)
                }
            case "approvalResolved":
                let id = payload?["approvalID"]?.stringValue
                state.waiting.removeAll { $0.id == id }
            case "reconnecting":
                state.stickyToolMood = nil
                state.stickyToolTitle = nil
                state.stickyToolBanner = nil
                state.recoveryTitle = "Reconnecting…"
                state.recoveryMarquee = "Reconnecting to model…"
            case "waitingForNetwork":
                state.stickyToolMood = nil
                state.stickyToolTitle = nil
                state.stickyToolBanner = nil
                state.recoveryTitle = "Waiting for Network…"
                state.recoveryMarquee = "Waiting for Network…"
            case "error":
                if let msg = payload?["message"]?.stringValue, !msg.isEmpty {
                    state.lastError = compact(msg, tail: false, maxChars: 160)
                }
            case "finished":
                state.failed = payload?["reason"]?.stringValue == "failed"
                state.turnOpen = false
                state.thinking = ""
                state.messageText = ""
                state.activeTools.removeAll()
                state.stickyToolMood = nil
                state.stickyToolTitle = nil
                state.stickyToolBanner = nil
                state.waiting.removeAll()
            case TaskEvent.stateKind:
                if let taskState = payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)), taskState.isTerminal {
                    if state.turnOpen, taskState == .failed || taskState == .interrupted {
                        state.failed = true
                    }
                    state.turnOpen = false
                    state.thinking = ""
                    state.messageText = ""
                    state.activeTools.removeAll()
                    state.stickyToolMood = nil
                    state.stickyToolTitle = nil
                    state.stickyToolBanner = nil
                    state.waiting.removeAll()
                }
            default:
                break
            }
        }
    }

    private static func buildSnapshot(
        from state: IncrementalState,
        id: String,
        title: String,
        projectName: String?,
        isWorking: Bool
    ) -> PetHUDSessionState {
        let hasWaiting = isWorking && !state.waiting.isEmpty

        let mood: PetHUDMood
        let activityTitle: String
        let marquee: String
        var completedAt: Double?

        if isWorking {
            if let approval = state.waiting.last {
                mood = .needsInput
                if let question = approval.questionText {
                    activityTitle = "Question"
                    marquee = question
                } else {
                    activityTitle = approval.tool.isEmpty ? "Approval Required" : "Approval: \(approval.tool)"
                    marquee = approval.detail.isEmpty ? (approval.tool.isEmpty ? "Waiting for approval" : approval.tool) : approval.detail
                }
            } else if let rTitle = state.recoveryTitle {
                mood = .retrying
                activityTitle = rTitle
                marquee = state.recoveryMarquee ?? title
            } else if !state.activeTools.isEmpty {
                let latest = state.activeTools.last!
                mood = state.activeTools.count > 1 ? .waitingTool : (isFileEditTool(latest.name) ? .typing : .toolUse)
                activityTitle = state.activeTools.count == 1 ? "Executing tool…" : "Executing \(state.activeTools.count) tools…"
                marquee = latest.text
            } else if let stickyMood = state.stickyToolMood {
                mood = stickyMood
                activityTitle = state.stickyToolTitle ?? "Executing tool…"
                marquee = state.stickyToolBanner ?? title
            } else if !state.messageText.isEmpty {
                mood = .happy
                activityTitle = "Replying…"
                marquee = state.messageText
            } else {
                mood = .thinking
                activityTitle = "Thinking…"
                marquee = state.thinking.isEmpty ? title : state.thinking
            }
        } else if state.failed {
            mood = .sad
            activityTitle = "Failed"
            marquee = state.lastError ?? "Turn failed"
        } else {
            mood = .idle
            activityTitle = "Done"
            marquee = state.lastCompletedReply.isEmpty ? title : state.lastCompletedReply
            completedAt = state.lastEventAt
        }

        return PetHUDSessionState(
            id: id,
            title: title,
            project: projectName,
            mood: mood,
            activityTitle: activityTitle,
            marqueeText: marquee,
            runningTools: state.activeTools.count,
            waitingApproval: hasWaiting,
            isWorking: isWorking,
            isFailed: !isWorking && state.failed,
            completedAt: completedAt,
            updatedAt: state.lastEventAt,
            pendingApproval: hasWaiting ? state.waiting.last : nil
        )
    }

    private static func isFileEditTool(_ raw: String) -> Bool {
        guard let tool = AgentToolName.canonical(raw) else { return false }
        return tool == .fileEdit || tool == .fileWrite || tool == .fileCreate
    }

    private static func compact(_ raw: String, tail: Bool, maxChars: Int) -> String {
        let squashed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard squashed.count > maxChars else { return squashed }
        return tail ? String(squashed.suffix(maxChars)) : String(squashed.prefix(maxChars - 1)) + "…"
    }
}

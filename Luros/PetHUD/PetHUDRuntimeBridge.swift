import CAppXPC
import Foundation
import LurosCore
import LurosProtocol

/// Mirrors foreground `ChatRuntime` conversations into `pet-state.json` so the
/// pet HUD stays responsive in real time even when running without the daemon.
@MainActor
final class PetHUDRuntimeBridge {
    static let shared = PetHUDRuntimeBridge()

    private weak var runtime: ChatRuntime?
    private var projectNames: [String: String] = [:]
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
        let replayingIDs = Set(runtime.records.values.filter { $0.replay != nil }.compactMap { $0.sessionID ?? $0.summary.id.uuidString })
        let items = runtime.records.values
            .filter { $0.isListedInWidgets && $0.replay == nil }
            .map { record -> PetHUDSessionState in
                let project = record.summary.projectName.map { projectNames[$0] ?? $0 }
                return Self.sessionState(from: record, projectName: project)
            }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.id < rhs.id
            }
            .prefix(16)

        let states = Array(items)
        let activeCount = runtime.records.values.count { $0.summary.isWorking }
        PetHUDController.shared.handleActiveWorkCountChanged(activeCount)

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

    private static func sessionState(from record: ChatRecord, projectName: String?) -> PetHUDSessionState {
        var waiting: [PetHUDPendingApproval] = []
        var activeTools: [(id: String, name: String, text: String)] = []
        var stickyToolMood: PetHUDMood?
        var stickyToolTitle: String?
        var stickyToolBanner: String?
        var thinking = ""
        var messageText = ""
        var lastCompletedReply = ""
        var lastError: String?
        var recoveryTitle: String?
        var recoveryMarquee: String?
        var turnOpen = false
        var failed = false
        var lastEventAt = record.summary.lastInteraction.timeIntervalSince1970

        for event in record.events {
            let payload = event.payload
            let ts = event.time.timeIntervalSince1970
            if ts > lastEventAt { lastEventAt = ts }

            switch event.kind {
            case "prompt", "steer", "messageStarted":
                turnOpen = true
                failed = false
                lastError = nil
                recoveryTitle = nil
                recoveryMarquee = nil
                thinking = ""
                messageText = ""
                activeTools.removeAll()
                stickyToolMood = nil
                stickyToolTitle = nil
                stickyToolBanner = nil
                waiting.removeAll()
            case "messageDiscarded":
                messageText = ""
            case "thinking":
                if let delta = payload?["text"]?.stringValue ?? payload?["delta"]?.stringValue, !delta.isEmpty {
                    thinking = compact(thinking + delta, tail: true, maxChars: 220)
                }
                stickyToolMood = nil
                stickyToolTitle = nil
                stickyToolBanner = nil
                recoveryTitle = nil
            case "text", "message":
                if let text = payload?["text"]?.stringValue ?? payload?["delta"]?.stringValue, !text.isEmpty {
                    let isDelta = (payload?["delta"]?.stringValue != nil) || event.kind == "text"
                    messageText = isDelta
                        ? compact(messageText + text, tail: true, maxChars: 220)
                        : compact(text, tail: true, maxChars: 220)
                    lastCompletedReply = messageText
                }
                stickyToolMood = nil
                stickyToolTitle = nil
                stickyToolBanner = nil
                recoveryTitle = nil
            case "toolCallPreparing":
                let tool = payload?["tool"]?.stringValue ?? ""
                if !tool.isEmpty {
                    let canonical = AgentToolName.canonical(tool)?.rawValue ?? tool
                    stickyToolMood = isFileEditTool(tool) ? .typing : .toolUse
                    stickyToolTitle = "Executing tool…"
                    stickyToolBanner = canonical
                }
                recoveryTitle = nil
            case "toolCall":
                let id = payload?["id"]?.stringValue ?? UUID().uuidString
                let tool = payload?["tool"]?.stringValue ?? "tool"
                let banner = ToolCallBanner(tool: tool, arguments: payload?["arguments"]?.stringValue, title: tool)
                let label = banner.file.map { "\(banner.reason) · \($0)" } ?? banner.reason
                activeTools.removeAll { $0.id == id }
                activeTools.append((id, tool, label))
                stickyToolMood = activeTools.count > 1 ? .waitingTool : (isFileEditTool(tool) ? .typing : .toolUse)
                stickyToolTitle = activeTools.count == 1 ? "Executing tool…" : "Executing \(activeTools.count) tools…"
                stickyToolBanner = label
                recoveryTitle = nil
            case "toolResult":
                let id = payload?["id"]?.stringValue
                if let id, let idx = activeTools.firstIndex(where: { $0.id == id }) {
                    let entry = activeTools.remove(at: idx)
                    let output = payload?["output"]?.stringValue ?? ""
                    if let change = ToolCallBanner.lineChange(in: output) {
                        stickyToolBanner = "\(entry.text) +\(change.added) -\(change.removed)"
                    } else {
                        stickyToolBanner = entry.text
                    }
                } else if !activeTools.isEmpty {
                    activeTools.removeLast()
                }
            case "approvalRequested":
                if payload?["approvalID"]?.stringValue != nil {
                    let parsed = PetHUDApprovalParser.parse(from: payload)
                    waiting.removeAll { $0.id == parsed.id }
                    waiting.append(parsed)
                }
            case "approvalResolved":
                let id = payload?["approvalID"]?.stringValue
                waiting.removeAll { $0.id == id }
            case "reconnecting":
                stickyToolMood = nil
                stickyToolTitle = nil
                stickyToolBanner = nil
                recoveryTitle = "Reconnecting…"
                recoveryMarquee = "Reconnecting to model…"
            case "waitingForNetwork":
                stickyToolMood = nil
                stickyToolTitle = nil
                stickyToolBanner = nil
                recoveryTitle = "Waiting for Network…"
                recoveryMarquee = "Waiting for Network…"
            case "error":
                if let msg = payload?["message"]?.stringValue, !msg.isEmpty {
                    lastError = compact(msg, tail: false, maxChars: 160)
                }
            case "finished":
                failed = payload?["reason"]?.stringValue == "failed"
                turnOpen = false
                thinking = ""
                messageText = ""
                activeTools.removeAll()
                stickyToolMood = nil
                stickyToolTitle = nil
                stickyToolBanner = nil
                waiting.removeAll()
            case TaskEvent.stateKind:
                if let state = payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)), state.isTerminal {
                    if turnOpen, state == .failed || state == .interrupted {
                        failed = true
                    }
                    turnOpen = false
                    thinking = ""
                    messageText = ""
                    activeTools.removeAll()
                    stickyToolMood = nil
                    stickyToolTitle = nil
                    stickyToolBanner = nil
                    waiting.removeAll()
                }
            default:
                break
            }
        }

        let isWorking = record.summary.isWorking
        let hasWaiting = isWorking && !waiting.isEmpty
        let title = String(record.summary.displayTitle.prefix(80))
        let id = record.sessionID ?? record.summary.id.uuidString

        let mood: PetHUDMood
        let activityTitle: String
        let marquee: String
        var completedAt: Double?

        if isWorking {
            if let approval = waiting.last {
                mood = .needsInput
                if let question = approval.questionText {
                    activityTitle = "Question"
                    marquee = question
                } else {
                    activityTitle = approval.tool.isEmpty ? "Approval Required" : "Approval: \(approval.tool)"
                    marquee = approval.detail.isEmpty ? (approval.tool.isEmpty ? "Waiting for approval" : approval.tool) : approval.detail
                }
            } else if let rTitle = recoveryTitle {
                mood = .retrying
                activityTitle = rTitle
                marquee = recoveryMarquee ?? title
            } else if !activeTools.isEmpty {
                let latest = activeTools.last!
                mood = activeTools.count > 1 ? .waitingTool : (isFileEditTool(latest.name) ? .typing : .toolUse)
                activityTitle = activeTools.count == 1 ? "Executing tool…" : "Executing \(activeTools.count) tools…"
                marquee = latest.text
            } else if let stickyMood = stickyToolMood {
                mood = stickyMood
                activityTitle = stickyToolTitle ?? "Executing tool…"
                marquee = stickyToolBanner ?? title
            } else if !messageText.isEmpty {
                mood = .happy
                activityTitle = "Replying…"
                marquee = messageText
            } else {
                mood = .thinking
                activityTitle = "Thinking…"
                marquee = thinking.isEmpty ? title : thinking
            }
        } else if failed {
            mood = .sad
            activityTitle = "Failed"
            marquee = lastError ?? "Turn failed"
        } else {
            mood = .idle
            activityTitle = "Done"
            marquee = lastCompletedReply.isEmpty ? title : lastCompletedReply
            completedAt = lastEventAt
        }

        return PetHUDSessionState(
            id: id,
            title: title,
            project: projectName,
            mood: mood,
            activityTitle: activityTitle,
            marqueeText: marquee,
            runningTools: activeTools.count,
            waitingApproval: hasWaiting,
            isWorking: isWorking,
            isFailed: !isWorking && failed,
            completedAt: completedAt,
            updatedAt: lastEventAt,
            pendingApproval: hasWaiting ? waiting.last : nil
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

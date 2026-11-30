import SwiftUI
import Translation
import UIKit

/// What a finished thought has been translated into, kept by the thought's id
/// rather than by the row: the list rebuilds a row whenever anything around
/// it changes, and the translation must survive that.
enum ChatThoughtTranslation {
    struct State: Equatable {
        /// What the system translated the thought into, growing as the
        /// request streams.
        var text: String
        /// The reader asked for the words they were written in again.
        var showingOriginal: Bool
        var running: Bool
        var failed: Bool
    }

    private static var states: [UUID: State] = [:]
    private static var order: [UUID] = []
    private static let limit = 64

    static func state(for id: UUID) -> State? {
        states[id]
    }

    /// The words a row draws: the translation while it is the one chosen,
    /// the thought's own otherwise.
    static func text(for id: UUID, original: String) -> String {
        guard let state = states[id], !state.showingOriginal, !state.text.isEmpty else {
            return original
        }
        return state.text
    }

    /// What the row's height depends on: which of the two texts it shows. Zero
    /// for the thought's own, so a row that has never been translated stamps
    /// exactly as it did before.
    static func shownLength(_ id: UUID) -> Int {
        guard let state = states[id], !state.showingOriginal else { return 0 }
        return state.text.count
    }

    static func begin(_ id: UUID) {
        set(id, State(text: "", showingOriginal: false, running: true, failed: false))
    }

    static func setText(_ id: UUID, _ text: String) {
        guard var state = states[id] else { return }
        state.text = text
        state.running = true
        state.failed = false
        states[id] = state
    }

    static func finish(_ id: UUID, failed: Bool) {
        guard var state = states[id] else { return }
        state.running = false
        state.failed = failed
        states[id] = state
    }

    /// Shows the other of the two texts; answers whether there is a
    /// translation to come back to.
    static func toggle(_ id: UUID) -> Bool {
        guard var state = states[id], !state.text.isEmpty else { return false }
        state.showingOriginal.toggle()
        states[id] = state
        return true
    }

    private static func set(_ id: UUID, _ state: State) {
        if states[id] == nil {
            order.append(id)
        }
        states[id] = state
        while order.count > limit, let oldest = order.first {
            order.removeFirst()
            states[oldest] = nil
        }
    }
}

/// Runs one system translation of a finished thought into the language the
/// interface is drawn in, a paragraph at a time so the reader sees the words
/// arrive rather than a pause. The request lives in a one-point SwiftUI host
/// in the window's controller, so rebuilding the row it was asked from does
/// not cancel it.
@MainActor
enum ThinkingTranslation {
    /// The language the reader chose for the interface, which is what the
    /// translation goes into; the system's when nothing is chosen.
    static var targetCode: String {
        Bundle.main.preferredLocalizations.first ?? "en"
    }

    @available(iOS 18.0, *)
    static var targetLanguage: Locale.Language {
        Locale.Language(identifier: targetCode)
    }

    /// iOS 18 and later translate on the device, through the system's own
    /// session. Below that the framework cannot be asked at all, so the
    /// anonymous Edge endpoint does the same work over the network.
    static func translate(
        _ text: String,
        onChunk: @escaping (String) -> Void,
        onFinish: @escaping (Bool) -> Void,
    ) {
        if #available(iOS 18.0, *) {
            // The system's own session first — it keeps the text on the
            // device — and the network endpoint when it cannot run, such as
            // for a language pair nobody downloaded.
            translateWithSystem(text, into: targetLanguage, onChunk: onChunk) { failed in
                if failed {
                    BingTranslation.translate(text, to: targetCode, onChunk: onChunk, onFinish: onFinish)
                } else {
                    onFinish(false)
                }
            }
        } else {
            BingTranslation.translate(text, to: targetCode, onChunk: onChunk, onFinish: onFinish)
        }
    }

    @available(iOS 18.0, *)
    private static func translateWithSystem(
        _ text: String,
        into target: Locale.Language,
        onChunk: @escaping (String) -> Void,
        onFinish: @escaping (Bool) -> Void,
    ) {
        guard let root = rootViewController() else {
            onFinish(true)
            return
        }
        var host: UIHostingController<ThinkingTranslationHost>!
        host = UIHostingController(rootView: ThinkingTranslationHost(
            text: text,
            target: target,
            onChunk: onChunk,
            onFinish: { failed in
                teardown(host: host)
                onFinish(failed)
            },
        ))
        host.view.backgroundColor = .clear
        host.view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        host.view.isUserInteractionEnabled = false
        root.addChild(host)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
    }

    /// The paragraphs a thought is translated in. A paragraph longer than one
    /// request takes is broken at its lines, so the request stays bounded
    /// without cutting a sentence in the middle.
    static func chunks(of text: String, limit: Int = 1200) -> [String] {
        var chunks: [String] = []
        for paragraph in text.components(separatedBy: "\n\n") {
            let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.count <= limit {
                chunks.append(trimmed)
                continue
            }
            var current = ""
            for line in trimmed.components(separatedBy: "\n") {
                if !current.isEmpty, current.count + line.count + 1 > limit {
                    chunks.append(current)
                    current = line
                } else {
                    current = current.isEmpty ? line : current + "\n" + line
                }
            }
            if !current.isEmpty { chunks.append(current) }
        }
        return chunks.isEmpty ? [text] : chunks
    }

    @available(iOS 18.0, *)
    private static func rootViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        var root = window?.rootViewController
        while let presented = root?.presentedViewController { root = presented }
        return root
    }

    @available(iOS 18.0, *)
    private static func teardown(host: UIViewController) {
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
    }
}

/// The invisible view the translation session needs: `translationTask` is the
/// only way the framework hands a session out, and it has to be a SwiftUI
/// view's task. It reports the growing translation, then whether it failed.
@available(iOS 18.0, *)
private struct ThinkingTranslationHost: View {
    let text: String
    let target: Locale.Language
    let onChunk: (String) -> Void
    let onFinish: (Bool) -> Void

    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .translationTask(configuration) { session in
                do {
                    try await session.prepareTranslation()
                    var translated = ""
                    for chunk in ThinkingTranslation.chunks(of: text) {
                        let response = try await session.translate(chunk)
                        translated += translated.isEmpty ? response.targetText : "\n\n" + response.targetText
                        onChunk(translated)
                    }
                    onFinish(false)
                } catch {
                    onFinish(true)
                }
            }
            .onAppear {
                configuration = TranslationSession.Configuration(source: nil, target: target)
            }
    }
}
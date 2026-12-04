import LurosProtocol
import SnapKit
import UIKit

/// One call inside a summary's steps: a line naming it — the tool's symbol,
/// what the call is called, the reason the agent gave it — and, once the
/// reader opens it, what the call was told and what it answered
/// (`ToolCallDetail`, drawn as the trace's own page draws it). The line wraps
/// at the reading width rather than cutting a long name or reason off at the
/// arrow. aimini's chat lists a run this way: every call on one line, its
/// instruction and its result folded under it, one call at a time.
final class ChatToolCallRow: UIView {
    /// The call was folded or unfolded: the row holding this has to measure
    /// itself again.
    @objc dynamic var onToggle: (() -> Void)?
    let stepID: UUID

    private var step: ChatMessage
    /// Where each opened call's blocks were scrolled to, by call id and the
    /// block's place in it. The row is rebuilt when its result grows and the
    /// list reuses it for another step, so the reader's place in a long
    /// output has to be kept outside any one row.
    private static var blockOffsets: [String: CGFloat] = [:]
    private static var blockOffsetOrder: [String] = []
    private let line = UIControl()
    private let icon = UIImageView()
    /// The call's name and, after it in a smaller grey, the reason the agent
    /// gave: one label, so a name or reason longer than the line wraps
    /// instead of being cut short at the trailing edge.
    private let titleLabel = UILabel()
    private var showsReason = false
    private var reasonText: String?
    private let chevron = UIImageView()
    private let body = UIStackView()
    private var showsBody = false
    /// What this row was last given, without its strings.
    private var shownShape: ChatMessageShape?

    /// What the line and the folded sections are drawn with.
    private enum Style {
        /// The line is never shorter than a touch target's worth of room.
        static let lineHeight: CGFloat = 28
        static let iconSize: CGFloat = 15
        static let chevronSize: CGFloat = 11
        /// Between the symbol, the name, the reason and the arrow.
        static let spacing: CGFloat = 6
        /// Above and below the line's text inside its touch-target height.
        static let verticalPadding: CGFloat = 4
        /// Between the line and the sections under it.
        static let bodySpacing: CGFloat = 8
        static let sectionSpacing: CGFloat = 12
        /// The tallest a call's instruction is drawn: a command is a line or
        /// two, and a box the size of a result's would take the page.
        static let commandHeightLimit: CGFloat = 120
        /// The tallest a call's result is drawn: past it the text scrolls
        /// inside its panel, as aimini's do.
        static let blockHeightLimit: CGFloat = 180

        static var titleFont: UIFont {
            UIFontMetrics(forTextStyle: .subheadline).scaledFont(
                for: .systemFont(ofSize: 14, weight: .medium),
            )
        }

        static var reasonFont: UIFont {
            UIFont.preferredFont(forTextStyle: .footnote)
        }
    }

    init(step: ChatMessage) {
        stepID = step.id
        self.step = step
        super.init(frame: .zero)

        line.isAccessibilityElement = false
        line.addTarget(self, action: #selector(toggle), for: .touchUpInside)
        addSubview(line)

        icon.contentMode = .scaleAspectFit
        icon.tintColor = .secondaryLabel
        icon.isAccessibilityElement = false
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.addSubview(icon)

        titleLabel.font = Style.titleFont
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 0
        titleLabel.lineBreakMode = .byWordWrapping
        line.addSubview(titleLabel)

        chevron.image = UIImage(
            systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: Style.chevronSize, weight: .semibold),
        )
        chevron.tintColor = .tertiaryLabel
        chevron.contentMode = .scaleAspectFit
        chevron.isAccessibilityElement = false
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.addSubview(chevron)

        body.axis = .vertical
        body.spacing = Style.sectionSpacing
        body.isHidden = true
        addSubview(body)

        line.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.height.greaterThanOrEqualTo(Style.lineHeight).priority(999)
        }
        body.snp.makeConstraints { make in
            make.top.equalTo(line.snp.bottom)
            make.leading.trailing.bottom.equalToSuperview()
        }
        icon.snp.makeConstraints { make in
            make.leading.equalToSuperview()
            make.centerY.equalToSuperview()
            make.size.equalTo(Style.iconSize)
        }
        chevron.snp.makeConstraints { make in
            make.trailing.equalToSuperview()
            make.centerY.equalToSuperview()
            make.size.equalTo(Style.chevronSize + 4)
        }
        titleLabel.snp.makeConstraints { make in
            make.leading.equalTo(icon.snp.trailing).offset(Style.spacing)
            make.trailing.equalTo(chevron.snp.leading).offset(-Style.spacing)
            make.centerY.equalToSuperview()
            make.top.greaterThanOrEqualToSuperview().offset(Style.verticalPadding)
            make.bottom.lessThanOrEqualToSuperview().offset(-Style.verticalPadding)
        }

        configure(step)
        updateChevron(animated: false)
        shownShape = ChatMessageShape(step)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(step:)")
    }

    /// The same call with more of its result, or a new one: what the line
    /// says changes in place, and a call the reader opened stays open.
    func show(_ step: ChatMessage) {
        let shape = ChatMessageShape(step)
        guard shape != shownShape else { return }
        shownShape = shape
        self.step = step
        configure(step)
        updateChevron(animated: false)
    }

    /// The reader folded or unfolded this call since its step last changed:
    /// the row follows that, leaving a step that has not changed alone.
    /// Answers whether anything changed.
    @discardableResult
    func applyExpansion() -> Bool {
        // The step, not the id this row was made with: the list measures a
        // step in a row it reuses for the next one.
        guard ChatTraceExpansion.isExpanded(call: step.id) != showsBody else { return false }
        configure(step)
        updateChevron(animated: false)
        return true
    }

    private func configure(_ step: ChatMessage, animated: Bool = false) {
        icon.image = UIImage(systemName: ToolSymbol.name(for: step.tool))
            ?? UIImage(systemName: "wrench.and.screwdriver")
        let reason = (step.banner?.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        showsReason = !reason.isEmpty && reason != step.text
        reasonText = showsReason ? reason : nil
        applyLine()
        showsBody = ChatTraceExpansion.isExpanded(call: step.id)
        rebuildBody(step)
        if animated {
            animateBody()
        }
        updateAccessibility()
    }

    /// The call's name and, after it, the reason as a grey run in the same
    /// paragraph: one label wraps where the words run out, which two labels
    /// side by side could not — the reason's box was cut off at the arrow.
    private func applyLine() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 1
        let text = NSMutableAttributedString(string: step.text, attributes: [
            .font: Style.titleFont,
            .foregroundColor: UIColor.label,
            .paragraphStyle: paragraph,
        ])
        if let reasonText {
            text.append(NSAttributedString(string: " " + reasonText, attributes: [
                .font: Style.reasonFont,
                .foregroundColor: UIColor.secondaryLabel,
                .paragraphStyle: paragraph,
            ]))
        }
        titleLabel.attributedText = text
    }

    /// The two fonts are scaled by hand, so a new text size rebuilds the run
    /// rather than letting the label scale what it was given.
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
        applyLine()
    }

    /// The sections under the line: each argument by name, then the result.
    /// A call not opened has none, so it measures as its line alone.
    // Sizing and display use separate views but the same decoded sections.
    // Keep only the most recent call; include the payload to reject late results.
    private static var lastSections: (shape: ChatMessageShape, values: [ToolCallDetail.Section])?

    private static func sections(for step: ChatMessage) -> [ToolCallDetail.Section] {
        let shape = ChatMessageShape(step)
        if let cached = lastSections, cached.shape == shape { return cached.values }
        let values = ToolCallSections.sections(of: step)
        lastSections = (shape, values)
        return values
    }

    private func rebuildBody(_ step: ChatMessage) {
        for view in body.arrangedSubviews {
            body.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        body.layer.removeAllAnimations()
        body.alpha = 1
        body.transform = .identity
        if showsBody {
            for (index, section) in Self.sections(for: step).enumerated() {
                // aimini caps a tool's instruction and result and scrolls the
                // rest inside the panel; a command's box is much shorter than
                // a result's, which is what the reader came to read.
                let sectionView = ToolCallSectionView(
                    section: section,
                    maximumBlockHeight: section.kind == .command
                        ? Style.commandHeightLimit
                        : Style.blockHeightLimit,
                )
                // New output arrives while the reader is part-way through the
                // old: the rebuilt panel goes back to where they were.
                let key = "\(step.id.uuidString)#\(index)"
                if let offset = Self.blockOffsets[key] {
                    sectionView.restoreBlockScroll(to: offset)
                }
                sectionView.onBlockScroll = { offset in
                    Self.rememberBlockOffset(offset, key: key)
                }
                body.addArrangedSubview(sectionView)
            }
        }
        body.isHidden = body.arrangedSubviews.isEmpty
        body.snp.updateConstraints { make in
            make.top.equalTo(line.snp.bottom).offset(body.isHidden ? 0 : Style.bodySpacing)
        }
    }

    /// The sections arriving, as aimini unfolds them: they fade in and
    /// settle down into place. The list gives the row its new height in one
    /// step, so growing it here is not ours to animate.
    private func animateBody() {
        guard showsBody, window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        body.alpha = 0
        body.transform = CGAffineTransform(translationX: 0, y: -6)
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
            self.body.alpha = 1
            self.body.transform = .identity
        }
    }

    private func updateChevron(animated: Bool) {
        let turn = CGAffineTransform(rotationAngle: showsBody ? .pi / 2 : 0)
        guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled else {
            chevron.transform = turn
            return
        }
        UIView.animate(withDuration: 0.2) { self.chevron.transform = turn }
    }

    /// Folded, the row is one stop that opens the call; open, the row is a
    /// container so every section under it is read on its own.
    private func updateAccessibility() {
        let value = showsReason ? reasonText : nil
        if showsBody {
            isAccessibilityElement = false
            line.isAccessibilityElement = true
            line.accessibilityLabel = step.text
            line.accessibilityValue = value
            line.accessibilityTraits = .button
            line.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Collapse")) { [weak self] _ in
                    self?.toggle()
                    return true
                },
            ]
        } else {
            isAccessibilityElement = true
            accessibilityLabel = step.text
            accessibilityValue = value
            accessibilityTraits = .button
            accessibilityCustomActions = nil
            line.isAccessibilityElement = false
        }
    }

    override func accessibilityActivate() -> Bool {
        guard !showsBody else { return false }
        toggle()
        return true
    }

    @objc dynamic private func toggle() {
        ChatTraceExpansion.setExpanded(call: step.id, !showsBody)
        configure(step, animated: true)
        updateChevron(animated: true)
        onToggle?()
    }

    /// Keeps the newest place per block, bounded so a session's every call
    /// cannot grow this without end.
    private static func rememberBlockOffset(_ offset: CGFloat, key: String) {
        if blockOffsets[key] == nil {
            blockOffsetOrder.append(key)
        }
        blockOffsets[key] = offset
        while blockOffsetOrder.count > 128 {
            blockOffsets[blockOffsetOrder.removeFirst()] = nil
        }
    }
}

/// The symbol a call is drawn with, by the tool it names: one per family, so
/// a run reads as what it did rather than as a list of names, as aimini's
/// call rows do.
enum ToolSymbol {
    /// The SF Symbol a call is drawn with: a branch for the operations that
    /// move refs, and the bin for the one that deletes one.
    static func name(for tool: String?) -> String {
        guard let tool, let name = AgentToolName.canonical(tool) else { return fallback }
        return switch name {
        case .gitBranchDelete:
            "trash"
        case .gitTag:
            "tag"
        case .gitStash:
            "archivebox"
        case .gitRestore:
            "arrow.uturn.backward"
        case .gitClean:
            "trash.slash"
        case .fileRead, .fileList, .fileGrep, .fileFind, .fileShow:
            "doc.text.magnifyingglass"
        case .fileWrite, .fileEdit, .fileCreate:
            "square.and.pencil"
        case .shellRun:
            "terminal"
        case .gitStatus, .gitDiff, .gitLog, .gitCommitDetail, .gitBranches, .gitRemoteList,
             .gitStage, .gitUnstage, .gitCommit, .gitInit, .gitBranchCreate, .gitBranchCheckout,
             .gitBranchRename, .gitMerge, .gitMergeAbort, .gitFetch, .gitPull, .gitPush, .gitClone,
             .gitSquash, .gitRemoteSet, .gitRemoteRemove, .gitResetToRemote, .gitReadSettings,
             .gitSetAuthor, .gitSaveCredential, .gitRemoveCredential, .gitCreateRepository,
             .gitCreateIssue, .gitIssue, .gitPullRequest:
            "arrow.triangle.branch"
        case .projectBuild, .toolchainSelfTest:
            "hammer"
        case .packageInstall, .packageRemove, .packageList, .packagePublish, .packageRelease, .packageConfirmLoaded:
            "shippingbox"
        case .conversationCompact:
            "arrow.down.right.and.arrow.up.left"
        case .screenCapture, .screenReadTree, .screenInteract, .deviceRespring:
            "iphone"
        case .logRead:
            "text.alignleft"
        case .crashList, .crashRead, .crashSymbolicate:
            "exclamationmark.triangle"
        case .memoryList, .memorySave, .memoryDelete:
            "externaldrive"
        case .skillList, .skillRead, .skillSave, .skillRemove:
            "book"
        case .conversationCreate, .conversationSend, .conversationList, .conversationRead,
             .conversationStop:
            "bubble.left.and.bubble.right"
        case .webSearch, .webFetch:
            "globe"
        case .todoList, .todoWrite, .conversationPlan:
            "checklist"
        case .notificationSend:
            "bell"
        case .questionAsk:
            "questionmark.bubble"
        case .runMode:
            "slider.horizontal.3"
        case .feedbackSend, .feedbackRead, .feedbackEdit:
            "exclamationmark.bubble"
        case .templateList, .projectList, .projectCreate, .projectRename, .projectDelete,
             .projectCheckDistribution, .projectSetEnvironment:
            "square.grid.2x2"
        case .toolchainList, .sdkList, .toolchainSetup, .sdkImport, .sdkAnalyzeFramework,
             .sdkReadHeader:
            "gearshape.2"
        }
    }

    /// A tool this build does not know, such as an MCP server's.
    private static let fallback = "wrench.and.screwdriver"
}

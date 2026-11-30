import LurosCore
import LurosProtocol
import Then
import UIKit

/// Builds the selected targets in order, with separate progress and results.
/// Retry keeps successful packages and runs only the unfinished targets.
/// Sharing takes one artifact; publishing can take both without rebuilding.
@MainActor
final class DistributionBuildController: TableController {
    private enum Stage: Int {
        case preparing, compiling, running, packaging, verifying, readyToDistribute

        /// luros-build's own stages, or a workspace's script's
        /// (`ExternalBuild`: `script`, then `verify`).
        static func stages(for method: ProjectBuildMethod) -> [Stage] {
            method == .script ? [.preparing, .running, .verifying, .readyToDistribute] : [.preparing, .compiling, .packaging, .verifying, .readyToDistribute]
        }

        var title: String {
            switch self {
            case .preparing: String(localized: "Preparing")
            case .compiling: String(localized: "Compiling")
            case .running: String(localized: "Running Build Script")
            case .packaging: String(localized: "Packaging")
            case .verifying: String(localized: "Verifying Package")
            case .readyToDistribute: String(localized: "Ready to Distribute")
            }
        }

        init(event: String) {
            switch event {
            case "check": self = .preparing
            case "script": self = .running
            case "package": self = .packaging
            case "verify": self = .verifying
            default: self = .compiling
            }
        }
    }

    private enum Section: Hashable {
        case progress(BuildBootstrap), outcome(BuildBootstrap)
    }

    private enum Row: Hashable {
        case stage(BuildBootstrap, Stage), outcome(BuildBootstrap), finding(BuildBootstrap, Int), install
    }

    private struct Result {
        var stage = Stage.preparing
        var state: TaskState?
        var message: String?
        var artifact: BuildArtifact?
        var findings: [ProjectDiagnostic] = []
    }

    private struct RowContent: Equatable {
        var row: Row
        var text: String?
        var secondaryText: String?
    }

    private let projectName: String
    private let projectID: String
    private let targets: [BuildBootstrap]
    private let method: ProjectBuildMethod
    /// What the build is made for: an `.ipa` has no bootstrap to choose
    /// between, so it is chosen in Debug or Release.
    private let configuration: BuildConfiguration
    /// Whether the build makes one app as an `.ipa`, which this page can
    /// put on the device; a package is the installer's business.
    private let isIPA: Bool
    @objc private dynamic var installStatus: String?
    private var installWork: Task<Void, Never>?
    private var results: [BuildBootstrap: Result] = [:]
    private var activeTarget: BuildBootstrap?
    private var work: Task<Void, Never>?
    private lazy var stepCells: [Row: TaskStepCell] = Dictionary(uniqueKeysWithValues: targets.flatMap { target in
        Stage.stages(for: method).map { stage in
            (Row.stage(target, stage), TaskStepCell(stage: String(stage.rawValue)))
        }
    })
    private var ipaArtifact: BuildArtifact? {
        guard isIPA, let target = targets.first, let artifact = results[target]?.artifact, artifact.isIPA else { return nil }
        return artifact
    }
    private var logLines: [String] = []
    @objc private dynamic weak var logPage: TaskLogController?
    private var dataSource: TableDataSource<Section, Row, RowContent>!
    /// While the package is read back for Share Package or Publish to
    /// Repository: neither starts again until it is done.
    @objc private dynamic var isPreparingPackage = false {
        didSet { distributeButton.isEnabled = !isPreparingPackage }
    }

    /// The menus read the page as they open, so neither is rebuilt when the
    /// build ends or a package is being read back.
    @objc private dynamic lazy var distributeButton: UIBarButtonItem = .init(
        title: String(localized: "Distribute"),
        menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { completion([]); return }
            completion(distributionActions(anchor: distributeButton))
        }]),
    ).then {
        // iOS 26's prominent style (the same value), a bold title before it
        $0.style = .done
    }

    @objc private dynamic lazy var moreButton = UIBarButtonItem(
        image: UIImage(systemName: "ellipsis"),
        menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.moreMenuElements() ?? [])
        }]),
    ).then { $0.accessibilityLabel = String(localized: "More") }

    /// Distribute's choices once there is a package, then the log.
    @objc private dynamic func moreMenuElements() -> [UIMenuElement] {
        var elements: [UIMenuElement] = []
        if !items.isEmpty, work == nil {
            elements.append(UIMenu(options: .displayInline, children: distributionActions(anchor: moreButton)))
        }
        elements.append(UIAction(title: String(localized: "Build Log"), image: UIImage(systemName: "doc.plaintext")) { [weak self] _ in
            self?.openLog()
        })
        return elements
    }

    /// Share Package and Publish to Repository; an `.ipa` is only shared,
    /// since a package repository takes no app. The share sheet points at
    /// `anchor`, the item whose menu they were chosen from.
    @objc private dynamic func distributionActions(anchor: UIBarButtonItem) -> [UIMenuElement] {
        let attributes: UIMenuElement.Attributes = isPreparingPackage ? .disabled : []
        let packages = items
        let shares = packages.map { item in
            UIKit.UIAction(
                title: isIPA ? String(localized: "Share .ipa") : (packages.count > 1 ? item.title : String(localized: "Share Package")),
                image: UIImage(systemName: "square.and.arrow.up"),
                attributes: attributes,
            ) { [weak self, weak anchor] _ in
                guard let anchor else { return }
                self?.sharePackage(item, from: anchor)
            }
        }
        guard !isIPA else { return shares }
        let shareActions: [UIMenuElement] = packages.count > 1
            ? [UIMenu(title: String(localized: "Share Package"), image: UIImage(systemName: "square.and.arrow.up"), children: shares)]
            : shares
        return shareActions + [
            UIAction(
                title: String(localized: "Publish to Repository"),
                image: UIImage(systemName: "shippingbox"),
                attributes: attributes,
            ) { [weak self] _ in
                self?.publish()
            },
            UIAction(
                title: String(localized: "Publish to GitHub Release"),
                image: UIImage(systemName: "tag"),
                attributes: attributes,
            ) { [weak self] _ in
                self?.publishRelease()
            },
        ]
    }

    init(
        projectName: String,
        projectID: String,
        targets: [BuildBootstrap],
        method: ProjectBuildMethod,
        configuration: BuildConfiguration = .release,
        isIPA: Bool = false,
    ) {
        self.projectName = projectName
        self.projectID = projectID
        self.targets = targets
        self.method = method
        self.configuration = configuration
        self.isIPA = isIPA
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(projectName:projectID:targets:method:configuration:isIPA:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = isIPA
            ? (configuration == .debug ? String(localized: "Debug") : String(localized: "Release"))
            : targets.map(\.rawValue).joined(separator: " / ")
        navigationItem.largeTitleDisplayMode = .never
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Build")
        dataSource = TableDataSource(
            tableView: tableView,
            identifier: { $0.row },
        ) { [weak self] tableView, indexPath, content in
            if case .stage = content.row {
                return self?.stepCells[content.row]
            }
            let cell = tableView.dequeueReusableCell(withIdentifier: "Build", for: indexPath)
            self?.configure(cell, value: content)
            return cell
        }
        dataSource.headerTitle = { [multiple = targets.count > 1] section in
            if case let .progress(target) = section {
                return multiple ? target.rawValue : String(localized: "Steps")
            }
            return nil
        }
        start()
    }

    // MARK: - Rows

    private func configure(_ cell: UITableViewCell, value: RowContent) {
        var content: UIListContentConfiguration = switch value.row {
        case .finding: .explanatoryCell()
        default: .stackedValueCell()
        }
        content.text = value.text
        content.secondaryText = value.secondaryText
        content.secondaryTextProperties.color = .secondaryLabel
        cell.accessoryView = nil
        cell.selectionStyle = .none
        cell.isAccessibilityElement = true
        cell.accessibilityTraits = .staticText
        cell.accessibilityValue = nil
        switch value.row {
        case .stage:
            break
        case let .outcome(target):
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.numberOfLines = 0
            let stopped = results[target]?.state == .cancelled
            content.image = UIImage(systemName: stopped ? "stop.circle.fill" : "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = stopped ? .secondaryLabel : .systemRed
        case .finding:
            content.image = UIImage(systemName: "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = .systemOrange
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.numberOfLines = 0
        case .install:
            content.textProperties.numberOfLines = 0
            content.textProperties.color = .secondaryLabel
        }
        cell.contentConfiguration = content
        cell.accessibilityLabel = [value.text, value.secondaryText].compactMap { $0 }.joined(separator: ", ")
    }

    @objc private dynamic func updateRows() {
        var sections: [(Section, [RowContent])] = []
        for target in targets {
            let result = results[target]
            let stages = Stage.stages(for: method).map { stage in
                let row = Row.stage(target, stage)
                let state: EnvironmentTaskProgress.StageState
                if let result, result.state == .succeeded || stage.rawValue < result.stage.rawValue {
                    state = .done
                } else if let result, stage == result.stage, result.state != nil {
                    state = .failed
                } else if let result, stage == result.stage, activeTarget == target {
                    state = .running(nil)
                } else {
                    state = .pending
                }
                let status: String = switch state {
                case .done: String(localized: "Completed")
                case .running: String(localized: "In Progress")
                case .failed: result?.state == .cancelled ? String(localized: "Stopped") : String(localized: "Failed")
                default: work == nil ? String(localized: "Not Started") : String(localized: "Waiting")
                }
                stepCells[row]?.show(state, status: status, animated: tableView.window != nil && !UIAccessibility.isReduceMotionEnabled, title: stage.title)
                return RowContent(row: row, text: stage.title)
            }
            sections.append((.progress(target), stages))
            var rows: [RowContent] = []
            if let result {
                if let message = result.message {
                    let title = result.state == .cancelled ? String(localized: "Stopped") : String(localized: "Failed")
                    rows.append(RowContent(row: .outcome(target), text: title, secondaryText: EnvironmentTaskProgress.readableDetail(message)))
                }
                rows += result.findings.enumerated().map { index, finding in
                    RowContent(row: .finding(target, index), text: DistributionAdvice.title(of: finding), secondaryText: DistributionAdvice.advice(for: finding))
                }
            }
            if isIPA, let installStatus {
                rows.append(RowContent(row: .install, text: installStatus))
            }
            if !rows.isEmpty { sections.append((.outcome(target), rows)) }
        }
        dataSource.update(sections, reconfigure: true)
    }

    @objc private dynamic func updateNavigation() {
        let running = work != nil
        navigationController?.isModalInPresentation = running
        navigationItem.hidesBackButton = running
        var buttons: [UIBarButtonItem] = []
        if running {
            buttons.append(UIBarButtonItem(
                title: String(localized: "Stop"),
                primaryAction: UIAction { [weak self] _ in self?.work?.cancel() },
            ))
        } else {
            let finishedCount = items.count
            if finishedCount > 0 { buttons.append(distributeButton) }
            if finishedCount < targets.count {
                buttons.append(UIBarButtonItem(
                    title: String(localized: "Retry"),
                    primaryAction: UIAction { [weak self] _ in self?.start() },
                ))
            }
        }
        navigationItem.rightBarButtonItems = buttons + [moreButton]
    }

    // MARK: - The build

    @objc private dynamic func start() {
        guard work == nil, !isPreparingPackage else { return }
        let pending = targets.filter { results[$0]?.artifact == nil }
        guard !pending.isEmpty else { return }
        for target in pending { results[target] = nil }
        work = Task { [weak self] in
            guard let self else { return }
            var completed = 0
            for target in pending {
                guard !Task.isCancelled else { break }
                activeTarget = target
                results[target] = Result()
                logLines.append("▸ " + target.rawValue)
                logPage?.update(logLines)
                updateRows()
                do {
                    try Task.checkCancellation()
                    let artifact = try await build(projectID: projectID, target: target)
                    results[target]?.artifact = artifact
                    results[target]?.state = .succeeded
                    completed += 1
                } catch {
                    if Task.isCancelled || error is CancellationError {
                        results[target]?.state = .cancelled
                        results[target]?.message = String(localized: "Distribution stopped. You can try again.")
                        break
                    }
                    results[target]?.state = .failed
                    results[target]?.message = error.readableMessage
                }
            }
            activeTarget = nil
            work = nil
            updateNavigation()
            updateRows()
            if completed > 0 { StarPrompt.buildsCompleted(completed, from: self) }
            if ipaArtifact != nil, presentedViewController == nil { askToInstall() }
        }
        updateNavigation()
        updateRows()
    }

    private func build(projectID: String, target: BuildBootstrap) async throws -> BuildArtifact {
        let handle = try await LurosService.app.buildStart(
            projectID: projectID,
            configuration: configuration,
            bootstrap: target,
        )
        return try await withTaskCancellationHandler {
            var artifact: BuildArtifact?
            var succeeded = false
            var failure: String?
            for try await event in LurosService.app.events(of: handle) {
                try Task.checkCancellation()
                record(event)
                if event.kind == "stage", let name = event.payload?["stage"]?.stringValue {
                    let next = Stage(event: name)
                    if next != results[target]?.stage {
                        results[target]?.stage = next
                        updateRows()
                    }
                } else if event.kind == "artifact" {
                    // persisted-read: a live task event, not saved data
                    artifact = try event.payload?.decode(BuildArtifact.self)
                } else if event.kind == "diagnostic",
                          let finding = try? event.payload?.decode(ProjectDiagnostic.self),
                          finding.code.hasPrefix("distribution.")
                {
                    results[target]?.findings.append(finding)
                } else if event.kind == TaskEvent.stateKind {
                    succeeded = event.payload?["state"]?.stringValue == TaskState.succeeded.rawValue
                    failure = event.payload?["message"]?.stringValue
                }
            }
            try Task.checkCancellation()
            guard succeeded, let artifact, artifact.bootstrap == target.rawValue, artifact.isIPA == isIPA else {
                throw LurosError(
                    .internal,
                    failure ?? (method == .script
                        ? String(localized: "The package could not be built. Check the build script’s log and try again.")
                        : String(localized: "The package could not be built. Check the project’s build description and try again.")),
                )
            }
            return artifact
        } onCancel: {
            Task { try? await LurosService.app.buildCancel(taskID: handle.taskID) }
        }
    }

    // MARK: - Installing the app

    /// Asked once the build has made an `.ipa`: the app can go on this
    /// device from here, the file being signed by the host as it installs.
    private func askToInstall() {
        guard installWork == nil, presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: String(localized: "Install on This Device?"),
            message: nil,
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: String(localized: "Not Now"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Install"), style: .default) { [weak self] _ in
            self?.install()
        })
        present(alert, animated: true)
    }

    /// The host unpacks the `.ipa`, signs it with the bootstrap's `ldid`
    /// and registers it through the bundled icli registrar, so the app appears on the Home
    /// Screen; its task's own outcome is what the row below says.
    @objc private dynamic func install() {
        guard installWork == nil, let artifact = ipaArtifact else { return }
        installStatus = String(localized: "Installing…")
        updateRows()
        installWork = Task { [weak self] in
            guard let self else { return }
            var failure: String?
            var succeeded = false
            do {
                let handle = try await LurosService.app.installPackage(
                    artifactID: artifact.artifactID,
                    digest: artifact.digest,
                )
                for try await event in LurosService.app.events(of: handle) {
                    if event.kind == TaskEvent.stateKind {
                        succeeded = event.payload?["state"]?.stringValue == TaskState.succeeded.rawValue
                        failure = event.payload?["message"]?.stringValue
                    }
                }
            } catch {
                failure = error.readableMessage
            }
            installStatus = succeeded
                ? String(localized: "Installed. Open it from the Home Screen.")
                : failure ?? String(localized: "The app could not be installed.")
            installWork = nil
            updateRows()
        }
    }

    /// The build's own words for the log: its stages, log lines and
    /// diagnostics, and how it ended.
    private func record(_ event: TaskEvent) {
        let line: String? = switch event.kind {
        case "stage": event.payload?["stage"]?.stringValue.map { "▸ " + $0 }
        case "log": event.payload?["line"]?.stringValue
        case "diagnostic": event.payload?["message"]?.stringValue
        case TaskEvent.stateKind:
            [event.payload?["state"]?.stringValue, event.payload?["message"]?.stringValue]
                .compactMap { $0 }.joined(separator: ": ")
        default: nil
        }
        guard let line else { return }
        logLines.append(line)
        logPage?.update(logLines)
    }

    @objc private dynamic func openLog() {
        let page = TaskLogController(lines: logLines)
        logPage = page
        navigationController?.pushViewController(page, animated: true)
    }

    /// The completed targets' packages, in build order, for sharing or publishing.
    private var items: [DistributionPublishing.Item] {
        targets.compactMap { target in
            guard let artifact = results[target]?.artifact else { return nil }
            return DistributionPublishing.Item(
                path: artifact.path,
                digest: artifact.digest,
                packageID: artifact.packageID,
                version: artifact.version,
                bootstrap: target,
            )
        }
    }

    private func sharePackage(_ item: DistributionPublishing.Item, from anchor: UIBarButtonItem) {
        guard work == nil, !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.share(item, from: self, anchor: anchor)
            isPreparingPackage = false
        }
    }

    @objc private dynamic func publish() {
        let packages = items
        guard !packages.isEmpty, work == nil, !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.publish(packages, from: self)
            isPreparingPackage = false
        }
    }

    @objc private dynamic func publishRelease() {
        let packages = items
        guard !packages.isEmpty, work == nil, !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.release(packages, projectName: projectName, from: self)
            isPreparingPackage = false
        }
    }
}

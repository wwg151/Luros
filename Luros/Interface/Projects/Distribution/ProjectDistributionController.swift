import LurosCore
import LurosProtocol
import UIKit

/// Pick the targets to build, or share, publish or remove existing local packages.
@MainActor
final class ProjectDistributionController: TableController {
    private enum Section: Hashable {
        case project, packages, icon, target
    }

    private enum Row: Hashable {
        case project, obfuscation(BuildConfiguration), package(String), publish, icon, target(BuildBootstrap), configuration(BuildConfiguration), unavailable
    }

    private struct RowContent: Equatable {
        var row: Row
        var text: String?
        var secondaryText: String?
        var spokenText: String?
        var spokenValue: String?
        var selected = false
        var enabled = true
        var iconBytes: Data?
    }

    private let projectName: String
    @objc private dynamic var displayName: String?
    private var project: DistributionProject.Manifest?
    @objc private dynamic var loadFailure: String?
    private var selectedTargets: Set<BuildBootstrap> = [.roothide]
    private var selectedConfiguration: BuildConfiguration = .release
    private var packages: [DistributionPackage] = []
    private var selectedPackages: Set<String> = []
    private var manuallyPickedNames: Set<String> = []
    private var packageReader: Task<Void, Never>?
    private var icon: DistributionIconFile?
    private var iconReader: Task<Void, Never>?
    private var repositoryReader: Task<Void, Never>?
    private var iconRepository: DistributionRepository?
    private weak var iconPage: DistributionIconController?
    @objc private dynamic var isPreparingPackage = false
    private var dataSource: TableDataSource<Section, Row, RowContent>!

    init(projectName: String) {
        self.projectName = projectName
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(projectName:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Distribute Project")
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: String(localized: "Build"),
            primaryAction: UIAction { [weak self] _ in self?.build() },
        )
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Distribution")
        dataSource = TableDataSource(tableView: tableView, identifier: { $0.row }) { [weak self] tableView, indexPath, content in
            let cell = tableView.dequeueReusableCell(withIdentifier: "Distribution", for: indexPath)
            self?.configure(cell, value: content)
            return cell
        }
        dataSource.allowsEditing = true
        dataSource.headerTitle = { section in
            switch section {
            case .project, .icon: nil
            case .packages: String(localized: "Packages")
            case .target: String(localized: "Target")
            }
        }
        dataSource.footerTitle = { [weak self] section in
            switch section {
            case .packages:
                String(localized: "Select packages to publish together, or share one from its row. Swipe left to remove a local package.")
            case .target:
                self?.project?.isIPA == true
                    ? String(localized: "Choose Debug or Release, then tap “Build”.")
                    : String(localized: "Select one or both targets, then tap “Build”. Each target is built separately.")
            case .project, .icon: nil
            }
        }
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            displayName = await (try? ProjectSummary.load())?.first { $0.name == self.projectName }?.displayTitle
            updateRows()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshPackages()
        refreshIcon()
        refreshIconRepository()
    }

    override func tableView(_: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle {
        if case .package = dataSource.itemIdentifier(for: indexPath) { return .delete }
        return .none
    }

    override func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !isPreparingPackage, case let .package(id) = dataSource.itemIdentifier(for: indexPath) else { return nil }
        let remove = UIContextualAction(style: .destructive, title: String(localized: "Remove")) { [weak self] _, _, completion in
            completion(false)
            self?.remove(id)
        }
        remove.image = UIImage(systemName: "trash")
        let actions = UISwipeActionsConfiguration(actions: [remove])
        actions.performsFirstActionWithFullSwipe = false
        return actions
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        switch dataSource.itemIdentifier(for: indexPath) {
        case let .package(id):
            guard !isPreparingPackage, let package = packages.first(where: { $0.artifactID == id }) else { return }
            manuallyPickedNames.insert(package.publishName)
            if selectedPackages.remove(id) == nil {
                for other in packages where other.publishName == package.publishName {
                    selectedPackages.remove(other.artifactID)
                }
                selectedPackages.insert(id)
            }
            updateRows()
        case .publish:
            publish()
        case .icon:
            showIcon()
        case let .target(target):
            if selectedTargets.remove(target) == nil { selectedTargets.insert(target) }
            updateRows()
        case let .configuration(configuration):
            selectedConfiguration = configuration
            updateRows()
        case let .obfuscation(configuration):
            navigationController?.pushViewController(
                ProjectObfuscationController(projectName: projectName, configuration: configuration),
                animated: true,
            )
        default:
            break
        }
    }

    private func configure(_ cell: UITableViewCell, value: RowContent) {
        var content: UIListContentConfiguration = value.row == .project ? .valueCell() : .stackedValueCell()
        content.text = value.text
        content.secondaryText = value.secondaryText
        cell.accessoryType = .none
        cell.accessoryView = nil
        cell.selectionStyle = .none
        cell.isAccessibilityElement = true
        cell.accessibilityTraits = .staticText
        cell.accessibilityCustomActions = nil
        switch value.row {
        case .project:
            break
        case .icon:
            if let bytes = value.iconBytes { content.image = UIImage(data: bytes, scale: 8) }
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case let .package(id):
            content.image = UIImage(systemName: value.selected ? "checkmark.circle.fill" : "circle")
            content.imageProperties.tintColor = value.selected ? .tintColor : .tertiaryLabel
            cell.selectionStyle = .default
            cell.accessibilityTraits = value.selected ? [.button, .selected] : .button
            cell.accessoryView = shareButton(for: id)
            cell.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Share Package")) { [weak self, weak cell] _ in
                    guard let self, let cell else { return false }
                    share(id, from: cell)
                    return true
                },
                UIAccessibilityCustomAction(name: String(localized: "Remove")) { [weak self] _ in
                    self?.remove(id) ?? false
                },
            ]
        case .publish:
            content.textProperties.color = value.enabled ? .tintColor : .tertiaryLabel
            cell.selectionStyle = value.enabled ? .default : .none
            cell.accessibilityTraits = value.enabled ? .button : [.button, .notEnabled]
        case .target, .configuration:
            cell.accessoryType = value.selected ? .checkmark : .none
            cell.selectionStyle = .default
            cell.accessibilityTraits = value.selected ? [.button, .selected] : .button
        case .obfuscation:
            content.image = UIImage(systemName: value.selected ? "lock.shield.fill" : "lock.shield")
            content.imageProperties.tintColor = value.selected ? .tintColor : .tertiaryLabel
            cell.selectionStyle = value.enabled ? .default : .none
            cell.accessibilityTraits = value.enabled ? .button : [.button, .notEnabled]
        case .unavailable:
            content.textProperties.numberOfLines = 0
            content.textProperties.color = .secondaryLabel
        }
        cell.contentConfiguration = content
        cell.accessibilityLabel = value.spokenText
            ?? [value.text, value.secondaryText].compactMap { $0 }.joined(separator: ", ")
        cell.accessibilityValue = value.spokenValue
    }

    @objc private dynamic func shareButton(for id: String) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "square.and.arrow.up"), for: .normal)
        button.accessibilityLabel = String(localized: "Share Package")
        button.sizeToFit()
        button.addAction(UIAction { [weak self, weak button] _ in
            guard let self, let button else { return }
            share(id, from: button)
        }, for: .touchUpInside)
        return button
    }

    @objc private dynamic func updateRows() {
        let canBuild = project?.method.canBuild == true
        var projectRows = [RowContent(row: .project, text: String(localized: "Project"), secondaryText: displayName ?? projectName)]
        if let message = loadFailure ?? project?.method.blocker {
            projectRows.append(RowContent(row: .unavailable, text: message))
        }
        if let project, project.method == .description {
            let configuration: BuildConfiguration = project.isIPA ? selectedConfiguration : .release
            let isOn = project.obfuscation[configuration.rawValue] ?? false
            let state = isOn ? String(localized: "On") : String(localized: "Off")
            let title = String(localized: "Protection")
            projectRows.append(RowContent(
                row: .obfuscation(configuration),
                text: title,
                secondaryText: state,
                spokenText: title,
                spokenValue: state,
                selected: isOn,
            ))
        }
        var sections: [(Section, [RowContent])] = [(.project, projectRows)]
        if !packages.isEmpty {
            let rows = packages.map { package in
                let state = package.state.title
                let date = package.createdAt.formatted(date: .abbreviated, time: .standard)
                return RowContent(
                    row: .package(package.artifactID),
                    text: package.bootstrap.rawValue,
                    secondaryText: "\(package.version) · \(date) · \(state)",
                    spokenText: "\(package.bootstrap.rawValue), \(package.version), \(date)",
                    spokenValue: state,
                    selected: selectedPackages.contains(package.artifactID),
                )
            }
            let publish = RowContent(row: .publish, text: String(localized: "Publish to Repository"), enabled: !isPreparingPackage && !selectedPackages.isEmpty)
            sections.append((.packages, rows + [publish]))
        }
        if let icon {
            sections.append((.icon, [RowContent(row: .icon, text: String(localized: "Image"), secondaryText: icon.localPath, iconBytes: icon.png)]))
        }
        if canBuild {
            sections.append((.target, project?.isIPA == true
                ? [BuildConfiguration.debug, .release].map { configuration in
                    RowContent(
                        row: .configuration(configuration),
                        text: configuration == .debug ? String(localized: "Debug") : String(localized: "Release"),
                        selected: configuration == selectedConfiguration,
                    )
                }
                : BuildBootstrap.allCases.map { target in
                    RowContent(row: .target(target), text: target.rawValue, selected: selectedTargets.contains(target))
                }))
        }
        dataSource.update(sections, reconfigure: true)
        navigationItem.rightBarButtonItem?.isEnabled = canBuild && !isPreparingPackage
            && (project?.isIPA == true || !selectedTargets.isEmpty)
    }

    @objc private dynamic func refreshPackages() {
        packageReader?.cancel()
        dataSource.beginLoad()
        packageReader = Task { [weak self] in
            guard let self else { return }
            do {
                let manifest = try await DistributionProject.resolve(named: projectName)
                guard !Task.isCancelled else { return }
                project = manifest
                loadFailure = nil
                updateRows()
                let linked = try? await LurosService.app.distributionRepositoryList(repositories: false).linked
                guard !Task.isCancelled else { return }
                let found = await DistributionPackages.all(
                    projectID: manifest.id,
                    package: manifest.package,
                    isWorkspace: manifest.method == .script,
                    repository: linked,
                )
                guard !Task.isCancelled else { return }
                show(found)
            } catch {
                guard !Task.isCancelled else { return }
                project = nil
                loadFailure = error.readableMessage
                show([])
            }
        }
    }

    /// Keep explicit choices. Only the newest unpublished build per package
    /// filename is picked automatically, so a batch never sends duplicates.
    private func show(_ found: [DistributionPackage]) {
        let before = Dictionary(packages.map { ($0.artifactID, $0) }, uniquingKeysWith: { first, _ in first })
        let picked = found.filter { package in
            guard manuallyPickedNames.contains(package.publishName), selectedPackages.contains(package.artifactID),
                  let earlier = before[package.artifactID]
            else { return false }
            return earlier.isPublished || !package.isPublished
        }
        var names = manuallyPickedNames
        let automatic = found.filter { package in
            !package.isPublished && !package.isPublishConflict && names.insert(package.publishName).inserted
        }
        selectedPackages = Set((picked + automatic).map(\.artifactID))
        packages = found
        updateRows()
    }

    /// Removes the build at once: the row's swipe and its VoiceOver action
    /// both come here, with no question between them.
    @discardableResult
    @objc private dynamic func remove(_ id: String) -> Bool {
        guard !isPreparingPackage, presentedViewController == nil,
              let package = packages.first(where: { $0.artifactID == id }), package.projectID == project?.id
        else { return false }
        packageReader?.cancel()
        isPreparingPackage = true
        updateRows()
        Task { [self] in
            do {
                try await DistributionPackages.remove(package)
                packages.removeAll { $0.artifactID == id }
                selectedPackages.remove(id)
            } catch {
                presentNotice(title: "Unable to Remove Build", message: error.readableMessage)
            }
            isPreparingPackage = false
            updateRows()
            refreshPackages()
            refreshIcon()
        }
        return true
    }

    @objc private dynamic func share(_ id: String, from anchor: UIView) {
        guard let package = packages.first(where: { $0.artifactID == id }), !isPreparingPackage, presentedViewController == nil else { return }
        isPreparingPackage = true
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.share(package.item, from: self, anchor: anchor) { [weak self] in
                self?.updateRows()
            }
            isPreparingPackage = false
            updateRows()
        }
    }

    @objc private dynamic func publish() {
        let chosen = packages.filter { selectedPackages.contains($0.artifactID) }
        guard !chosen.isEmpty, !isPreparingPackage else { return }
        isPreparingPackage = true
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.publish(chosen.map(\.item), from: self)
            isPreparingPackage = false
            updateRows()
        }
    }

    @objc private dynamic func refreshIcon() {
        iconReader?.cancel()
        let name = projectName
        iconReader = Task { [weak self] in
            let found = await DistributionProject.icon(named: name)
            guard let self, !Task.isCancelled else { return }
            icon = found
            updateRows()
        }
    }

    @objc private dynamic func refreshIconRepository() {
        repositoryReader?.cancel()
        repositoryReader = Task { [weak self] in
            let repository = try? await LurosService.app.distributionRepositoryList(repositories: false).linked
            guard let self, !Task.isCancelled else { return }
            iconRepository = repository
            iconPage?.updateRepository(repository)
        }
    }

    @objc private dynamic func showIcon() {
        guard let icon else { return }
        let page = DistributionIconController(projectName: projectName, icon: icon, repository: iconRepository) { [weak self] in
            self?.refreshIcon()
        }
        iconPage = page
        navigationController?.pushViewController(page, animated: true)
    }

    @objc private dynamic func build() {
        guard let project, project.method.canBuild, !isPreparingPackage else { return }
        let targets: [BuildBootstrap] = project.isIPA ? [.roothide] : BuildBootstrap.allCases.filter { selectedTargets.contains($0) }
        guard !targets.isEmpty else { return }
        navigationController?.pushViewController(
            DistributionBuildController(
                projectName: projectName,
                projectID: project.id,
                targets: targets,
                method: project.method,
                configuration: project.isIPA ? selectedConfiguration : .release,
                isIPA: project.isIPA,
            ),
            animated: true,
        )
    }
}

/// The project folder's identity, read from its own manifest after the
/// folder is resolved inside `Projects/`.
enum DistributionProject {
    struct Manifest: Sendable {
        var id: String
        var method: ProjectBuildMethod
        /// Nil for a workspace, whose script decides both values.
        var package: (id: String, version: String)?
        var packageID: String?
        var isIPA: Bool
        /// Per configuration, whether its `obfuscation` asks for anything.
        var obfuscation: [String: Bool]
        /// Per configuration, each option's state by the name it has in
        /// `obfuscation`: `swiftReflection` is on when it names anything but
        /// `full`, every other option is on when it is true.
        var obfuscationMembers: [String: [String: Bool]]
    }

    /// Reads the icon without fetching a repository or waiting for a build
    /// when the project's description already chooses the package ID.
    static func icon(named name: String) async -> DistributionIconFile? {
        guard let project = try? await resolve(named: name) else { return nil }
        let packageID: String?
        switch project.method {
        case .description: packageID = project.packageID
        case .script: packageID = await DistributionPackages.uniqueReleasePackageID(projectID: project.id)
        default: return nil
        }
        guard let packageID, !Task.isCancelled else { return nil }
        return await Task.detached { DistributionIconFile.read(projectName: name, packageID: packageID) }.value
    }
    /// The options the obfuscation page lists, by their name in `obfuscation`.
    static let obfuscationOptionNames = [
        "stringEncryption", "bogusControlFlow", "instructionSubstitution",
        "autoObjCRename", "deadStrip", "stripAll", "hideInlines",
        "cxxObfusheader", "swiftReflection",
    ]

    static func resolve(named name: String) async throws -> Manifest {
        try await Task.detached { () throws -> Manifest in
            guard let root = DataFolder.app.project(named: name), let canonical = CanonicalPath.resolve(root.path),
                  let projects = CanonicalPath.resolve(DataFolder.app.projects.path),
                  canonical == projects + "/" + name,
                  let manifest = CanonicalPath.resolve(root.appendingPathComponent("luros-project.json").path),
                  manifest == canonical + "/luros-project.json"
            else {
                throw LurosError(.notFound, String(localized: "This project is no longer available."))
            }
            let value = try JSONCoding.decode(JSONValue.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
            guard let id = value["projectID"]?.stringValue else {
                throw LurosError(.notFound, String(localized: "This project is no longer available."))
            }
            let method = ProjectBuildMethod(manifest: value)
            let packageID = method == .description ? value["package"]?["id"]?.stringValue : nil
            let package: (id: String, version: String)?
            if let packageID, let version = value["package"]?["version"]?.stringValue {
                package = (packageID, version)
            } else {
                package = nil
            }
            var obfuscation: [String: Bool] = [:]
            var obfuscationMembers: [String: [String: Bool]] = [:]
            for (name, config): (String, BuildConfiguration) in [("Debug", .debug), ("Release", .release)] {
                guard case let .object(members)? = value["configurations"]?[name]?["obfuscation"] else { continue }
                var options: [String: Bool] = [:]
                for option in obfuscationOptionNames {
                    options[option] = option == "swiftReflection"
                        ? ((members[option]?.stringValue).map { $0 != "full" } ?? false)
                        : members[option]?.boolValue == true
                }
                obfuscationMembers[config.rawValue] = options
                let hasPlugin: (String) -> Bool = { key in
                    if case let .array(items)? = members[key] {
                        return !items.isEmpty
                    }
                    return false
                }
                obfuscation[config.rawValue] = options.values.contains(true)
                    || members["objcHeaderMap"]?.stringValue != nil
                    || hasPlugin("clangPassPlugins")
                    || hasPlugin("swiftPassPlugins")
            }
            return Manifest(
                id: id,
                method: method,
                package: package,
                packageID: packageID,
                isIPA: value["package"]?["format"]?.stringValue == BuildArtifact.ipaFormat,
                obfuscation: obfuscation,
                obfuscationMembers: obfuscationMembers,
            )
        }.value
    }
}
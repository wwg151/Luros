import Darwin
import LurosCore
import LurosProtocol
import CryptoKit
import Foundation

/// A release package a build left in `Builds/`, offered only while the file
/// there still has the bytes the build recorded, so what is shared or
/// published is the package that build made, never built or packaged again.
struct DistributionPackage: Sendable {
    /// How far it has gone. Published (the linked repository's clone holds
    /// these bytes under the name publishing gives them) says more than
    /// Shared (a share sheet completed with them), which says more than
    /// Built.
    enum State {
        case built, shared, published

        var title: String {
            switch self {
            case .built: String(localized: "Built")
            case .shared: String(localized: "Shared")
            case .published: String(localized: "Published")
            }
        }
    }

    var artifactID: String
    var projectID: String
    var bootstrap: BuildBootstrap
    var packageID: String
    var version: String
    var file: URL
    /// `sha256:` of the file, as its build recorded it.
    var digest: String
    var isPublished: Bool

    var state: State {
        if isPublished {
            .published
        } else if SharedPackages.contains(digest) {
            .shared
        } else {
            .built
        }
    }

    /// What sharing and publishing take.
    var item: DistributionPublishing.Item {
        DistributionPublishing.Item(path: file.path, digest: digest, packageID: packageID, version: version, bootstrap: bootstrap)
    }
}

/// A built Android `.apk` left in `Builds/` (Debug or Release), offered on the
/// distribution page while the file on disk still matches its recorded SHA-256
/// digest so it can be shared or installed over Wireless ADB without rebuilding.
struct DistributionAPK {
    var artifactID: String
    var configuration: BuildConfiguration
    var packageID: String
    var version: String
    var file: URL
    var byteCount: Int64
    var digest: String
    var createdAt: Date

    var state: DistributionPackage.State {
        SharedPackages.contains(digest) ? .shared : .built
    }

    var item: DistributionPublishing.Item {
        DistributionPublishing.Item(apk: self)
    }
}

/// The release packages the distribution page offers, read from the
/// artifact records luros-build writes as mobile
/// (`Builds/artifacts/<artifactID>.json`: `ArtifactRecord` in LurosBuild,
/// which the app does not link), each file read back before it is offered.
enum DistributionPackages {
    /// The fields of `ArtifactRecord` read here.
    private struct Record: Decodable {
        var artifactID: String
        var projectID: String
        var configuration: String
        var bootstrap: String
        var path: String
        var digest: String
        var byteCount: Int64?
        var packageID: String
        var packageVersion: String
        var architecture: String
        var createdAt: Date
        /// `deb` or `ipa`; nil in a record from before an ipa could be built.
        var format: String?

        /// Whether this is an `.ipa`, which a package repository never takes.
        var isIPA: Bool { format == BuildArtifact.ipaFormat }
        /// Whether this is an `.apk`, which a package repository never takes.
        var isAPK: Bool { format == BuildArtifact.apkFormat }
    }

    private static var buildsFolder: URL {
        DataFolder.app.root.appendingPathComponent("Builds", isDirectory: true)
    }

    /// Per target, the newest release build of the project's `package` (its
    /// ID and version), or, for a workspace, whose script decides both, the
    /// newest release build's version. An older build of that version is
    /// taken instead when it is the one `repository` holds, since publishing
    /// never replaces a package under the same name. Read off the main
    /// thread.
    static func newest(
        projectID: String,
        package: (id: String, version: String)?,
        isWorkspace: Bool,
        repository: DistributionRepository?,
    ) async -> [BuildBootstrap: DistributionPackage] {
        guard isWorkspace || package != nil else { return [:] }
        return await Task.detached { () -> [BuildBootstrap: DistributionPackage] in
            let releases = records().filter { record in
                // LurosProject's `ConfigurationName` spelling, not the wire's
                record.projectID == projectID && record.configuration == "Release"
                    // An .ipa or .apk goes nowhere a package repository takes:
                    // only a deb is published, so neither is offered here.
                    && !record.isIPA
                    && !record.isAPK
                    && (package.map { record.packageID == $0.id && record.packageVersion == $0.version } ?? true)
            }
            let debs = repository.flatMap(debsFolder(of:))
            var found: [BuildBootstrap: DistributionPackage] = [:]
            for target in BuildBootstrap.allCases {
                let ofTarget = releases.filter { $0.bootstrap == target.rawValue }.sorted { $0.createdAt > $1.createdAt }
                let ofVersion = ofTarget.filter { $0.packageVersion == ofTarget.first?.packageVersion }
                let published = ofVersion.first.flatMap { newest in
                    debs.flatMap { publishedDigest(of: newest, in: $0) }
                }
                let preferred = ofVersion.filter { $0.digest == published } + ofVersion.filter { $0.digest != published }
                for record in preferred {
                    guard let file = try? verify(path: record.path, digest: record.digest) else { continue }
                    found[target] = DistributionPackage(
                        artifactID: record.artifactID,
                        projectID: record.projectID,
                        bootstrap: target,
                        packageID: record.packageID,
                        version: record.packageVersion,
                        file: file,
                        digest: record.digest,
                        isPublished: record.digest == published,
                    )
                    break
                }
            }
            return found
        }.value
    }

    /// For an Android Gradle project, the newest verified `.apk` per build
    /// configuration (`.release` and `.debug`) so already-built APKs can be
    /// shared or installed via Wireless ADB directly from Distribute….
    static func newestAPKs(projectID: String) async -> [BuildConfiguration: DistributionAPK] {
        await Task.detached { () -> [BuildConfiguration: DistributionAPK] in
            let apks = records().filter { record in
                record.projectID == projectID && record.isAPK
            }
            var found: [BuildConfiguration: DistributionAPK] = [:]
            for configuration in [BuildConfiguration.release, .debug] {
                let targetName = configuration == .release ? "Release" : "Debug"
                let candidates = apks
                    .filter { $0.configuration.caseInsensitiveCompare(targetName) == .orderedSame }
                    .sorted { $0.createdAt > $1.createdAt }
                for record in candidates {
                    guard let file = try? verify(path: record.path, digest: record.digest) else { continue }
                    let size: Int64 = record.byteCount
                        ?? ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0)
                    found[configuration] = DistributionAPK(
                        artifactID: record.artifactID,
                        configuration: configuration,
                        packageID: record.packageID,
                        version: record.packageVersion,
                        file: file,
                        byteCount: size,
                        digest: record.digest,
                        createdAt: record.createdAt,
                    )
                    break
                }
            }
            return found
        }.value
    }

    /// Workspace icons require one unambiguous package ID across verified debs.
    static func uniqueReleasePackageID(projectID: String) async -> String? {
        await Task.detached { () -> String? in
            var packageID: String?
            for record in records() where record.projectID == projectID && record.configuration == "Release" {
                if record.isIPA || record.isAPK || record.packageID == packageID { continue }
                guard (try? verify(path: record.path, digest: record.digest)) != nil else { continue }
                if packageID != nil { return nil }
                packageID = record.packageID
            }
            return packageID
        }.value
    }

    /// The build's file where the build left it, inside `Builds/`, with the
    /// bytes it recorded; throws saying which is not so.
    static func verify(path: String?, digest: String) throws -> URL {
        guard let path, let canonical = CanonicalPath.resolve(path),
              let builds = CanonicalPath.resolve(buildsFolder.path),
              CanonicalPath.isCanonical(canonical, inside: builds)
        else {
            throw LurosError(.notFound, String(localized: "The package is no longer available. Build it again."))
        }
        guard sha256(ofFileAt: canonical) == digest else {
            throw LurosError(.conflict, String(localized: "The package changed after it was built. Build it again before exporting."))
        }
        return URL(fileURLWithPath: canonical)
    }

    /// `<Package>_<Version>_<Architecture>.deb`, the name
    /// `distributionPublish` gives a package in the repository's `debs/`,
    /// the epoch's colon spelled `%3a` as dpkg-name does; nil for fields it
    /// refuses, so no other path is ever made from them.
    static func fileName(package: String, version: String, architecture: String) -> String? {
        let name = "\(package)_\(version.replacingOccurrences(of: ":", with: "%3a"))_\(architecture).deb"
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.+-~_%")
        guard !package.isEmpty, !version.isEmpty, !architecture.isEmpty,
              !name.hasPrefix("."), name.count <= 255,
              name.dropLast(4).allSatisfy(allowed.contains)
        else { return nil }
        return name
    }

    /// Removes only the named artifact's regular package and record, after
    /// verifying both live under Luros's Builds folder. Published repository
    /// files and build logs/products remain untouched.
    static func remove(_ package: DistributionPackage) async throws {
        try await Task.detached {
            guard UUID(uuidString: package.artifactID) != nil, UUID(uuidString: package.projectID) != nil,
                  let dataRoot = CanonicalPath.resolve(DataFolder.app.root.path),
                  let builds = CanonicalPath.resolve(buildsFolder.path), builds == dataRoot + "/Builds"
            else { throw LurosError(.notFound, String(localized: "The package is no longer available. Build it again.")) }
            let dataDirectory = try openDirectory(dataRoot)
            defer { close(dataDirectory) }
            let root = try openDirectory("Builds", relativeTo: dataDirectory)
            defer { close(root) }
            let records = try openDirectory("artifacts", relativeTo: root)
            defer { close(records) }
            let name = package.artifactID + ".json"
            let descriptor = openat(records, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_size > 0, metadata.st_size <= 1 << 20,
                  let data = try handle.read(upToCount: (1 << 20) + 1), data.count == metadata.st_size
            else { throw LurosError(.conflict, String(localized: "The package changed after it was built. Build it again before exporting.")) }
            let record = try JSONCoding.decode(Record.self, from: data)
            let work = builds + "/" + package.projectID + "/" + package.artifactID
            let directory = package.file.deletingLastPathComponent().path
            let recordPath = BootstrapRootPath.rebased(record.path, onto: builds)
            guard record.artifactID == package.artifactID, record.projectID == package.projectID,
                  record.digest == package.digest, !record.isIPA, !record.isAPK, record.configuration == "Release",
                  package.file.pathExtension == "deb", directory == work || directory == work + "/package",
                  CanonicalPath.resolve(recordPath) == package.file.path
            else { throw LurosError(.conflict, String(localized: "The package changed after it was built. Build it again before exporting.")) }
            let project = try openDirectory(package.projectID, relativeTo: root)
            defer { close(project) }
            let build = try openDirectory(package.artifactID, relativeTo: project)
            defer { close(build) }
            let container = try (directory == work ? build : openDirectory("package", relativeTo: build))
            defer { if container != build { close(container) } }
            let filename = package.file.lastPathComponent
            guard sha256(ofFileAt: filename, relativeTo: container) == package.digest else {
                throw LurosError(.conflict, String(localized: "The package changed after it was built. Build it again before exporting."))
            }
            guard unlinkat(container, filename, 0) == 0, unlinkat(records, name, 0) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }.value
    }

    private static func openDirectory(_ path: String, relativeTo directory: Int32 = AT_FDCWD) throws -> Int32 {
        let descriptor = openat(directory, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return descriptor
    }


    /// Every record that reads, in no particular order.
    private static func records() -> [Record] {
        let folder = buildsFolder.appendingPathComponent("artifacts", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.compactMap { name in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  var record = try? JSONCoding.decode(Record.self, from: data) else { return nil }
            // a build from before roothide renamed its root (issue #34)
            record.path = BootstrapRootPath.rebased(record.path, onto: folder.path)
            return record
        }
    }

    /// The linked repository's `debs/`, in its workspace project.
    private static func debsFolder(of repository: DistributionRepository) -> String? {
        guard let root = DataFolder.app.project(named: repository.projectName),
              let projects = CanonicalPath.resolve(DataFolder.app.projects.path),
              let clone = CanonicalPath.resolve(root.path),
              clone == projects + "/" + repository.projectName,
              let debs = CanonicalPath.resolve(clone + "/debs"),
              debs == clone + "/debs"
        else { return nil }
        return debs
    }

    /// The digest of the regular file the repository holds under the name
    /// `record`'s package is published as; nil when there is none.
    private static func publishedDigest(of record: Record, in debs: String) -> String? {
        guard let name = fileName(package: record.packageID, version: record.packageVersion, architecture: record.architecture)
        else { return nil }
        let path = debs + "/" + name
        var metadata = stat()
        guard lstat(path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        return sha256(ofFileAt: path)
    }

    /// `sha256:` and the file's hex digest, read a mebibyte at a time; nil
    /// when it cannot be read to its end.
    private static func sha256(ofFileAt path: String, relativeTo directory: Int32 = AT_FDCWD) -> String? {
        let descriptor = openat(directory, path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        var hash = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 1 << 20)
            } catch {
                return nil
            }
            // nil, not an empty piece, is the end of the file
            guard let chunk, !chunk.isEmpty else { break }
            hash.update(data: chunk)
        }
        return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// The packages a share sheet completed with, by digest, newest last, in
/// the app's defaults: what makes a package Shared.
enum SharedPackages {
    private static let key = "distribution.sharedPackages"
    private static let limit = 200

    static func contains(_ digest: String) -> Bool {
        UserDefaults.standard.stringArray(forKey: key)?.contains(digest) ?? false
    }

    static func record(_ digest: String) {
        var digests = UserDefaults.standard.stringArray(forKey: key)?.filter { $0 != digest } ?? []
        digests.append(digest)
        UserDefaults.standard.set(Array(digests.suffix(limit)), forKey: key)
    }
}

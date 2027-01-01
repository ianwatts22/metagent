import CryptoKit
import Foundation

public enum SkillPublishReadinessStatus: String, Codable, Sendable {
    case ready
    case blocked
    case incomplete
}

public enum SkillPublishFindingSeverity: String, Codable, Sendable {
    case warning
    case blocking
}

public struct SkillPublishFinding: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let severity: SkillPublishFindingSeverity
    public let relativePath: String?
    public let message: String
    public let remediation: String

    public init(
        id: String,
        severity: SkillPublishFindingSeverity,
        relativePath: String?,
        message: String,
        remediation: String
    ) {
        self.id = id
        self.severity = severity
        self.relativePath = relativePath
        self.message = message
        self.remediation = remediation
    }
}

public struct SkillPublishReadiness: Codable, Equatable, Sendable {
    public let status: SkillPublishReadinessStatus
    public let sourceHash: String?
    public let findings: [SkillPublishFinding]

    public init(
        status: SkillPublishReadinessStatus,
        sourceHash: String?,
        findings: [SkillPublishFinding]
    ) {
        self.status = status
        self.sourceHash = sourceHash
        self.findings = findings
    }
}

public enum SkillPublicationState: String, Codable, Sendable {
    case mirrored
    case updateBlocked = "update_blocked"
    case sourceMissing = "source_missing"
    case repositoryMissing = "repository_missing"
    case disabled
}

public struct SkillPublicationCatalog: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let localRepositoryPath: String
    public let skillsRelativePath: String
    public let remoteURL: String?

    public init(
        id: String,
        localRepositoryPath: String,
        skillsRelativePath: String = "skills",
        remoteURL: String? = nil
    ) {
        self.id = id
        self.localRepositoryPath = localRepositoryPath
        self.skillsRelativePath = skillsRelativePath
        self.remoteURL = remoteURL
    }
}

public struct SkillPublicationRecord: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let sourceCanonicalPath: String
    public let skillName: String
    public let catalogID: String
    public let destinationName: String
    public var sourceConfirmed: Bool?
    public var automaticMirroringEnabled: Bool
    public var state: SkillPublicationState
    public var lastMirroredHash: String?
    public var lastMirroredAt: Date?
    public var lastError: String?
    public var findings: [SkillPublishFinding]

    public init(
        id: String,
        sourceCanonicalPath: String,
        skillName: String,
        catalogID: String,
        destinationName: String,
        automaticMirroringEnabled: Bool = true,
        state: SkillPublicationState = .disabled,
        lastMirroredHash: String? = nil,
        lastMirroredAt: Date? = nil,
        lastError: String? = nil,
        findings: [SkillPublishFinding] = []
    ) {
        self.id = id
        self.sourceCanonicalPath = sourceCanonicalPath
        self.skillName = skillName
        self.catalogID = catalogID
        self.destinationName = destinationName
        self.automaticMirroringEnabled = automaticMirroringEnabled
        self.state = state
        self.lastMirroredHash = lastMirroredHash
        self.lastMirroredAt = lastMirroredAt
        self.lastError = lastError
        self.findings = findings
    }
}

public struct SkillPublicationSnapshot: Codable, Equatable, Sendable {
    public static let version = 1

    public let version: Int
    public var catalogs: [SkillPublicationCatalog]
    public var records: [SkillPublicationRecord]
    public var preferredCatalogID: String?

    /// Reuse the last successful destination, or a legacy store's uniquely
    /// successful catalog. Failed attempts must not erase that legacy default.
    public var preferredRepositoryPath: String? {
        if let catalog = catalogs.first(where: { $0.id == preferredCatalogID }) {
            return catalog.localRepositoryPath
        }
        let successfulIDs = Set(records.filter { $0.lastMirroredHash != nil }.map(\.catalogID))
        let successfulCatalogs = catalogs.filter { successfulIDs.contains($0.id) }
        return successfulCatalogs.count == 1 ? successfulCatalogs[0].localRepositoryPath : nil
    }

    public func destinationConflict(sourcePath: String, repositoryPath: String,
                                    destinationName: String) -> SkillPublicationRecord? {
        let repository = URL(fileURLWithPath: repositoryPath).resolvingSymlinksInPath().standardizedFileURL.path
        let source = URL(fileURLWithPath: sourcePath).resolvingSymlinksInPath().standardizedFileURL.path
        let catalogIDs = Set(catalogs.filter {
            URL(fileURLWithPath: $0.localRepositoryPath).resolvingSymlinksInPath().standardizedFileURL.path == repository
        }.map(\.id))
        // Stopped publications retain an existing public copy, but abandoned
        // attempts that never mirrored must not prevent its owner resuming.
        return records.first {
            catalogIDs.contains($0.catalogID) && $0.destinationName == destinationName
                && $0.sourceCanonicalPath != source
                && ($0.automaticMirroringEnabled || $0.lastMirroredHash != nil)
        }
    }

    public init(
        catalogs: [SkillPublicationCatalog] = [],
        records: [SkillPublicationRecord] = [],
        preferredCatalogID: String? = nil
    ) {
        self.version = Self.version
        self.catalogs = catalogs
        self.records = records
        self.preferredCatalogID = preferredCatalogID
    }

    public static let empty = SkillPublicationSnapshot()
}

public struct SkillPublicationReconcileReport: Equatable, Sendable {
    public let snapshot: SkillPublicationSnapshot
    public let mirroredRecordIDs: [String]
    public let blockedRecordIDs: [String]

    public init(
        snapshot: SkillPublicationSnapshot,
        mirroredRecordIDs: [String],
        blockedRecordIDs: [String]
    ) {
        self.snapshot = snapshot
        self.mirroredRecordIDs = mirroredRecordIDs
        self.blockedRecordIDs = blockedRecordIDs
    }
}

private struct SkillPublicationFile {
    let relativePath: String
    let sourceURL: URL
    let permissions: NSNumber?
    let byteCount: Int64
}

public extension MetagentCore {
    /// Canonical personal and project skills share the same publication flow.
    /// Runtime copies and links that resolve outside a canonical container do not.
    static func isSkillPublicationSource(_ sourcePath: String) -> Bool {
        isDirectPublicationSkill(URL(fileURLWithPath: sourcePath), in: nil)
    }

    static func loadSkillPublicationSnapshot(path: URL? = nil) -> SkillPublicationSnapshot {
        let url = path ?? skillPublicationStorePath()
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? skillPublicationDecoder().decode(
                SkillPublicationSnapshot.self,
                from: data
              ),
              snapshot.version == SkillPublicationSnapshot.version
        else {
            return .empty
        }
        return snapshot
    }

    private static func loadSkillPublicationSnapshotForMutation(
        path: URL? = nil
    ) throws -> SkillPublicationSnapshot {
        let url = path ?? skillPublicationStorePath()
        guard fileManager.fileExists(atPath: url.path) else { return .empty }

        do {
            let data = try Data(contentsOf: url)
            let snapshot = try skillPublicationDecoder().decode(
                SkillPublicationSnapshot.self,
                from: data
            )
            guard snapshot.version == SkillPublicationSnapshot.version else {
                throw publicationError(
                    "Publication settings use an unsupported version (\(snapshot.version))."
                )
            }
            return snapshot
        } catch {
            let recoveryURL = url.appendingPathExtension("unreadable")
            if !fileManager.fileExists(atPath: recoveryURL.path) {
                try? fileManager.copyItem(at: url, to: recoveryURL)
            }
            throw publicationError(
                "Publication settings could not be read, so Metagent left them unchanged. "
                    + "A recovery copy is at \(recoveryURL.path). \(error.localizedDescription)"
            )
        }
    }

    static func saveSkillPublicationSnapshot(
        _ snapshot: SkillPublicationSnapshot,
        path: URL? = nil
    ) throws {
        let url = path ?? skillPublicationStorePath()
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try skillPublicationEncoder().encode(snapshot).write(to: url, options: .atomic)
    }

    /// Enables continuous one-way local mirroring for one canonical skill.
    /// This never commits, pushes, changes repository visibility, or contacts GitHub.
    static func enableSkillPublication(
        sourcePath: String,
        skillName: String,
        repositoryPath: String,
        destinationName: String? = nil,
        remoteURL: String? = nil,
        storePath: URL? = nil,
        now: Date = Date()
    ) throws -> SkillPublicationReconcileReport {
        return try enableSkillPublication(
            sourcePath: sourcePath,
            skillName: skillName,
            repositoryPath: repositoryPath,
            destinationName: destinationName,
            remoteURL: remoteURL,
            storePath: storePath,
            now: now,
            allowedSourceRoot: nil
        )
    }

    #if DEBUG
    internal static func enableSkillPublicationForTesting(
        sourcePath: String,
        skillName: String,
        repositoryPath: String,
        destinationName: String? = nil,
        remoteURL: String? = nil,
        storePath: URL? = nil,
        now: Date = Date()
    ) throws -> SkillPublicationReconcileReport {
        let allowedSourceRoot = URL(fileURLWithPath: sourcePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .deletingLastPathComponent()
        return try enableSkillPublication(
            sourcePath: sourcePath,
            skillName: skillName,
            repositoryPath: repositoryPath,
            destinationName: destinationName,
            remoteURL: remoteURL,
            storePath: storePath,
            now: now,
            allowedSourceRoot: allowedSourceRoot
        )
    }
    #endif

    private static func enableSkillPublication(
        sourcePath: String,
        skillName: String,
        repositoryPath: String,
        destinationName: String?,
        remoteURL: String?,
        storePath: URL?,
        now: Date,
        allowedSourceRoot: URL?
    ) throws -> SkillPublicationReconcileReport {
        let source = URL(fileURLWithPath: sourcePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let repository = URL(fileURLWithPath: repositoryPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let destination = destinationName ?? source.lastPathComponent
        guard source.path == URL(fileURLWithPath: sourcePath).standardizedFileURL.path,
              isDirectPublicationSkill(source, in: allowedSourceRoot) else {
            throw publicationError("Publish from a personal or project .agents/skills folder.")
        }
        guard isValidPublicationName(destination) else {
            throw publicationError(
                "Use a lowercase skill destination containing only letters, numbers, and hyphens."
            )
        }

        var snapshot = try loadSkillPublicationSnapshotForMutation(path: storePath)
        if let conflict = snapshot.destinationConflict(sourcePath: source.path,
            repositoryPath: repository.path, destinationName: destination) {
            throw publicationError("This destination belongs to \(conflict.sourceCanonicalPath). Choose a different destination folder name.")
        }
        let catalogID = publicationCatalogID(repository.path)
        if let index = snapshot.catalogs.firstIndex(where: { $0.id == catalogID }) {
            let existing = snapshot.catalogs[index]
            snapshot.catalogs[index] = SkillPublicationCatalog(
                id: existing.id,
                localRepositoryPath: existing.localRepositoryPath,
                skillsRelativePath: existing.skillsRelativePath,
                remoteURL: remoteURL ?? existing.remoteURL
            )
        } else {
            snapshot.catalogs.append(SkillPublicationCatalog(
                id: catalogID,
                localRepositoryPath: repository.path,
                remoteURL: remoteURL
            ))
        }

        let recordID = publicationRecordID(
            sourcePath: source.path,
            catalogID: catalogID,
            destinationName: destination
        )
        let previous = snapshot.records.first { $0.id == recordID }
        var record = SkillPublicationRecord(
            id: recordID,
            sourceCanonicalPath: source.path,
            skillName: skillName,
            catalogID: catalogID,
            destinationName: destination,
            automaticMirroringEnabled: true,
            state: previous?.state ?? .disabled,
            lastMirroredHash: previous?.lastMirroredHash,
            lastMirroredAt: previous?.lastMirroredAt,
            lastError: previous?.lastError,
            findings: previous?.findings ?? []
        )
        record.sourceConfirmed = true
        if let index = snapshot.records.firstIndex(where: { $0.id == recordID }) {
            snapshot.records[index] = record
        } else {
            snapshot.records.append(record)
        }
        try saveSkillPublicationSnapshot(snapshot, path: storePath)
        let report = try reconcileSkillPublications(
            storePath: storePath,
            now: now,
            allowedSourceRoot: allowedSourceRoot
        )
        guard report.snapshot.records.first(where: { $0.id == recordID })?.state == .mirrored else {
            return report
        }
        var updated = report.snapshot
        updated.preferredCatalogID = catalogID
        try saveSkillPublicationSnapshot(updated, path: storePath)
        return SkillPublicationReconcileReport(
            snapshot: updated,
            mirroredRecordIDs: report.mirroredRecordIDs,
            blockedRecordIDs: report.blockedRecordIDs
        )
    }

    /// Stops watching without deleting the public copy. Removing a public
    /// bundle is an explicit unpublish operation, not a mirroring side effect.
    static func disableSkillPublication(
        recordID: String,
        storePath: URL? = nil
    ) throws -> SkillPublicationSnapshot {
        var snapshot = try loadSkillPublicationSnapshotForMutation(path: storePath)
        guard let index = snapshot.records.firstIndex(where: { $0.id == recordID }) else {
            return snapshot
        }
        snapshot.records[index].automaticMirroringEnabled = false
        snapshot.records[index].state = .disabled
        snapshot.records[index].lastError = nil
        try saveSkillPublicationSnapshot(snapshot, path: storePath)
        return snapshot
    }

    /// Reconciles all selected skills after launch, manual refresh, or one
    /// coalesced filesystem event. A blocked candidate never replaces the last
    /// safe public copy.
    static func reconcileSkillPublications(
        storePath: URL? = nil,
        now: Date = Date()
    ) throws -> SkillPublicationReconcileReport {
        return try reconcileSkillPublications(
            storePath: storePath,
            now: now,
            allowedSourceRoot: nil
        )
    }

    #if DEBUG
    internal static func reconcileSkillPublicationsForTesting(
        storePath: URL? = nil,
        now: Date = Date()
    ) throws -> SkillPublicationReconcileReport {
        let snapshot = try loadSkillPublicationSnapshotForMutation(path: storePath)
        guard let sourcePath = snapshot.records.first?.sourceCanonicalPath else {
            return SkillPublicationReconcileReport(
                snapshot: snapshot,
                mirroredRecordIDs: [],
                blockedRecordIDs: []
            )
        }
        let allowedSourceRoot = URL(fileURLWithPath: sourcePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .deletingLastPathComponent()
        return try reconcileSkillPublications(
            storePath: storePath,
            now: now,
            allowedSourceRoot: allowedSourceRoot
        )
    }
    #endif

    private static func reconcileSkillPublications(
        storePath: URL?,
        now: Date,
        allowedSourceRoot: URL?
    ) throws -> SkillPublicationReconcileReport {
        var snapshot = try loadSkillPublicationSnapshotForMutation(path: storePath)
        var mirrored: [String] = []
        var blocked: [String] = []
        let destinationCounts = Dictionary(
            grouping: snapshot.records.filter(\.automaticMirroringEnabled),
            by: { "\($0.catalogID)\u{1f}\($0.destinationName)" }
        ).mapValues(\.count)

        for index in snapshot.records.indices {
            guard snapshot.records[index].automaticMirroringEnabled else { continue }
            let record = snapshot.records[index]
            let destinationKey = "\(record.catalogID)\u{1f}\(record.destinationName)"
            if destinationCounts[destinationKey, default: 0] > 1 {
                let finding = publicationFinding(
                    id: "destination-collision",
                    message: "More than one canonical skill targets this public destination.",
                    remediation: "Choose a unique destination name for each selected skill."
                )
                snapshot.records[index].state = .updateBlocked
                snapshot.records[index].findings = [finding]
                snapshot.records[index].lastError = finding.message
                blocked.append(record.id)
                continue
            }
            guard let catalog = snapshot.catalogs.first(where: { $0.id == record.catalogID }) else {
                snapshot.records[index].state = .repositoryMissing
                snapshot.records[index].lastError = "The configured publication catalog is missing."
                blocked.append(record.id)
                continue
            }
            let source = URL(fileURLWithPath: record.sourceCanonicalPath)
                .resolvingSymlinksInPath()
                .standardizedFileURL
            guard source.path == record.sourceCanonicalPath,
                  isDirectPublicationSkill(source, in: allowedSourceRoot) else {
                let finding = publicationFinding(
                    id: "source-outside-primary-root",
                    message: "The source is outside a canonical skills folder.",
                    remediation: "Publish from a personal or project .agents/skills folder."
                )
                snapshot.records[index].state = .updateBlocked
                snapshot.records[index].findings = [finding]
                snapshot.records[index].lastError = finding.message
                blocked.append(record.id)
                continue
            }
            guard fileManager.fileExists(atPath: source.path) else {
                snapshot.records[index].state = .sourceMissing
                snapshot.records[index].lastError = "The canonical skill is missing; the public copy was retained."
                blocked.append(record.id)
                continue
            }

            guard record.sourceConfirmed == true else {
                snapshot.records[index].state = .updateBlocked
                snapshot.records[index].lastError = "Review source ownership and re-enable mirroring to continue."
                blocked.append(record.id)
                continue
            }
            let repository = URL(fileURLWithPath: catalog.localRepositoryPath)
            let rootUnchanged = repository.resolvingSymlinksInPath().standardizedFileURL.path
                == repository.standardizedFileURL.path
            let readiness = rootUnchanged ? assessSkillPublicationReadiness(
                sourcePath: source.path,
                repositoryPath: repository.path,
                skillsRelativePath: catalog.skillsRelativePath,
                destinationName: record.destinationName,
                allowedSourceRoot: allowedSourceRoot
            ) : SkillPublishReadiness(status: .blocked, sourceHash: nil, findings: [publicationFinding(
                id: "linked-repository",
                message: "The selected publishing checkout changed into a link.",
                remediation: "Select the publishing checkout again to approve its new location."
            )])
            snapshot.records[index].findings = readiness.findings
            guard readiness.status == .ready, let sourceHash = readiness.sourceHash else {
                snapshot.records[index].state = .updateBlocked
                snapshot.records[index].lastError = readiness.findings.first {
                    $0.severity == .blocking
                }?.message ?? "Publication readiness is incomplete."
                blocked.append(record.id)
                continue
            }

            let destination = repository
                .appendingPathComponent(catalog.skillsRelativePath, isDirectory: true)
                .appendingPathComponent(record.destinationName, isDirectory: true)
            let destinationHash = publicationDirectoryHash(destination)
            if snapshot.records[index].lastMirroredHash != sourceHash
                || destinationHash != sourceHash
            {
                do {
                    try mirrorSkillPublication(
                        source: source,
                        repository: repository,
                        skillsRelativePath: catalog.skillsRelativePath,
                        destinationName: record.destinationName,
                        previousHash: record.lastMirroredHash,
                        expectedHash: sourceHash
                    )
                    snapshot.records[index].lastMirroredHash = sourceHash
                    snapshot.records[index].lastMirroredAt = now
                    mirrored.append(record.id)
                } catch {
                    snapshot.records[index].state = .updateBlocked
                    snapshot.records[index].lastError = error.localizedDescription
                    blocked.append(record.id)
                    continue
                }
            }
            snapshot.records[index].state = .mirrored
            snapshot.records[index].lastError = nil
        }

        snapshot.catalogs.sort { $0.localRepositoryPath < $1.localRepositoryPath }
        snapshot.records.sort {
            if $0.skillName != $1.skillName { return $0.skillName < $1.skillName }
            return $0.sourceCanonicalPath < $1.sourceCanonicalPath
        }
        try saveSkillPublicationSnapshot(snapshot, path: storePath)
        return SkillPublicationReconcileReport(
            snapshot: snapshot,
            mirroredRecordIDs: mirrored.sorted(),
            blockedRecordIDs: blocked.sorted()
        )
    }

    static func assessSkillPublicationReadiness(
        sourcePath: String,
        repositoryPath: String,
        skillsRelativePath: String = "skills",
        destinationName: String,
        storePath: URL? = nil
    ) -> SkillPublishReadiness {
        let snapshot: SkillPublicationSnapshot
        do {
            snapshot = try loadSkillPublicationSnapshotForMutation(path: storePath)
        } catch {
            return SkillPublishReadiness(status: .blocked, sourceHash: nil, findings: [publicationFinding(
                id: "publication-store-unreadable",
                message: "The saved publication configuration could not be read.",
                remediation: "Restore the publication store before selecting a destination."
            )])
        }
        if let conflict = snapshot.destinationConflict(sourcePath: sourcePath,
            repositoryPath: repositoryPath, destinationName: destinationName) {
            return SkillPublishReadiness(status: .blocked, sourceHash: nil, findings: [publicationFinding(
                id: "destination-collision",
                message: "This destination belongs to \(conflict.sourceCanonicalPath).",
                remediation: "Choose a different destination folder name."
            )])
        }
        return assessSkillPublicationReadiness(
            sourcePath: sourcePath,
            repositoryPath: repositoryPath,
            skillsRelativePath: skillsRelativePath,
            destinationName: destinationName,
            allowedSourceRoot: nil
        )
    }

    #if DEBUG
    internal static func assessSkillPublicationReadinessForTesting(
        sourcePath: String,
        repositoryPath: String,
        skillsRelativePath: String = "skills",
        destinationName: String
    ) -> SkillPublishReadiness {
        let allowedSourceRoot = URL(fileURLWithPath: sourcePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .deletingLastPathComponent()
        return assessSkillPublicationReadiness(
            sourcePath: sourcePath,
            repositoryPath: repositoryPath,
            skillsRelativePath: skillsRelativePath,
            destinationName: destinationName,
            allowedSourceRoot: allowedSourceRoot
        )
    }
    #endif

    private static func assessSkillPublicationReadiness(
        sourcePath: String,
        repositoryPath: String,
        skillsRelativePath: String,
        destinationName: String,
        allowedSourceRoot: URL?
    ) -> SkillPublishReadiness {
        let source = URL(fileURLWithPath: sourcePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let repository = URL(fileURLWithPath: repositoryPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        var findings: [SkillPublishFinding] = []

        if source.path != URL(fileURLWithPath: sourcePath).standardizedFileURL.path
            || !isDirectPublicationSkill(source, in: allowedSourceRoot) {
            findings.append(publicationFinding(
                id: "source-outside-primary-root",
                message: "The source is outside a canonical skills folder.",
                remediation: "Publish from a personal or project .agents/skills folder."
            ))
        }

        guard fileManager.fileExists(atPath: source.path) else {
            return SkillPublishReadiness(
                status: .incomplete,
                sourceHash: nil,
                findings: [publicationFinding(
                    id: "source-missing",
                    message: "The canonical skill folder is missing.",
                    remediation: "Restore the canonical skill before publishing."
                )]
            )
        }
        guard isValidPublicationName(destinationName),
              isSafeRelativePublicationPath(skillsRelativePath)
        else {
            return SkillPublishReadiness(
                status: .blocked,
                sourceHash: nil,
                findings: [publicationFinding(
                    id: "unsafe-destination",
                    message: "The publication destination is not a safe relative skill path.",
                    remediation: "Use a lowercase skill name and a repository-relative skills directory."
                )]
            )
        }

        let destination = repository.appendingPathComponent(skillsRelativePath)
            .appendingPathComponent(destinationName)
        if (try? requireLocalSkill(source, confirmed: true)) == nil || isProtectedSkillLocation(destination)
            || recognizedExternalSkillEvidence(name: destinationName, path: destination) != nil {
            findings.append(publicationFinding(
                id: "managed-skill", message: "The source or destination needs ownership review.",
                remediation: "Use an unmanaged source you own and a separate publishing folder."
            ))
        }
        if !isUnsymlinkedDescendant(destination, of: repository) {
            findings.append(publicationFinding(
                id: "linked-destination",
                message: "The publication destination crosses a linked directory or skill.",
                remediation: "Use physical directories inside the selected publishing checkout."
            ))
        }

        if pathsOverlap(source, repository) {
            findings.append(publicationFinding(
                id: "overlapping-roots",
                message: "The canonical skill and public repository must not contain one another.",
                remediation: "Choose a separate public repository checkout."
            ))
        }
        if !fileManager.fileExists(atPath: repository.path)
            || !fileManager.fileExists(atPath: repository.appendingPathComponent(".git").path)
        {
            findings.append(publicationFinding(
                id: "repository-missing",
                message: "The publication destination is not a Git checkout.",
                remediation: "Choose an existing public repository checkout."
            ))
        }

        let skillFile = source.appendingPathComponent("SKILL.md")
        if !isRegularPublicationFile(skillFile) {
            findings.append(publicationFinding(
                id: "skill-file-missing",
                relativePath: "SKILL.md",
                message: "A regular SKILL.md file is required.",
                remediation: "Add a valid SKILL.md file to the canonical skill."
            ))
        } else {
            guard let text = try? String(contentsOf: skillFile, encoding: .utf8) else {
                findings.append(publicationFinding(
                    id: "invalid-skill-encoding",
                    relativePath: "SKILL.md",
                    message: "SKILL.md must be valid UTF-8 text.",
                    remediation: "Save SKILL.md as UTF-8 and retry."
                ))
                return SkillPublishReadiness(
                    status: .blocked,
                    sourceHash: nil,
                    findings: findings
                )
            }
            if !hasPublishableSkillFrontmatter(text) {
                findings.append(publicationFinding(
                    id: "invalid-frontmatter",
                    relativePath: "SKILL.md",
                    message: "SKILL.md needs non-empty YAML name and description fields.",
                    remediation: "Add name and description fields inside the opening frontmatter block."
                ))
            }
        }

        let sourceHash: String?
        do {
            let files = try publicationFiles(in: source, findings: &findings)
            sourceHash = findings.contains { $0.severity == .blocking } ? nil : try publicationContentHash(files)
        } catch {
            findings.append(publicationFinding(
                id: "bundle-unreadable",
                message: "The skill bundle could not be read safely.",
                remediation: "Fix unreadable files and retry."
            ))
            return SkillPublishReadiness(status: .incomplete, sourceHash: nil, findings: findings)
        }
        if let scriptInventory = try? inventorySkillScripts(path: source.path) {
            for missing in scriptInventory.missingReferences {
                findings.append(publicationFinding(
                    id: "missing-script:\(missing.relativePath)",
                    relativePath: missing.relativePath,
                    message: "A referenced bundled script is missing.",
                    remediation: "Bundle the script or remove the stale reference."
                ))
            }
        }
        let status: SkillPublishReadinessStatus = findings.contains {
            $0.severity == .blocking
        } ? .blocked : .ready
        return SkillPublishReadiness(
            status: status,
            sourceHash: status == .ready ? sourceHash : nil,
            findings: findings.sorted {
                ($0.relativePath ?? "", $0.id) < ($1.relativePath ?? "", $1.id)
            }
        )
    }
}

private func mirrorSkillPublication(
    source: URL,
    repository: URL,
    skillsRelativePath: String,
    destinationName: String,
    previousHash: String?,
    expectedHash: String
) throws {
    let repository = repository.standardizedFileURL
    let destination = repository.appendingPathComponent(skillsRelativePath)
        .appendingPathComponent(destinationName)
    guard isUnsymlinkedDescendant(destination, of: repository) else {
        throw publicationError("The publication destination crosses a linked directory or skill.")
    }
    var findings: [SkillPublishFinding] = []
    let files = try publicationFiles(in: source, findings: &findings)
    guard !findings.contains(where: { $0.severity == .blocking }) else {
        throw publicationError("The candidate changed after readiness validation.")
    }

    let skillsRoot = repository.appendingPathComponent(skillsRelativePath, isDirectory: true)
    try fileManager.createDirectory(at: skillsRoot, withIntermediateDirectories: true)
    let stage = skillsRoot.appendingPathComponent(".metagent-stage-\(UUID().uuidString)")
    let backup = skillsRoot.appendingPathComponent(".metagent-backup-\(UUID().uuidString)")
    try fileManager.createDirectory(at: stage, withIntermediateDirectories: true)
    var movedDestinationToBackup = false
    defer {
        if isUnsymlinkedDescendant(stage, of: repository) {
            try? fileManager.removeItem(at: stage)
        }
    }

    for file in files {
        let target = stage.appendingPathComponent(file.relativePath)
        try fileManager.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try fileManager.copyItem(at: file.sourceURL, to: target)
        if let permissions = file.permissions {
            try fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: target.path)
        }
    }

    try validateStagedPublication(stage, expectedHash: expectedHash)

    guard isUnsymlinkedDescendant(destination, of: repository),
          isUnsymlinkedDescendant(stage, of: repository) else {
        throw publicationError("The publication destination changed while staging the skill.")
    }

    try requireLocalSkill(source, confirmed: true)
    do {
        if fileManager.fileExists(atPath: destination.path) {
            guard let current = publicationDirectoryHash(destination), current == previousHash || current == expectedHash else {
                throw publicationError("The destination has independent changes. Review and move them aside before mirroring.")
            }
            if current == expectedHash { return }
            try fileManager.moveItem(at: destination, to: backup)
            movedDestinationToBackup = true
        }
        try fileManager.moveItem(at: stage, to: destination)
        if movedDestinationToBackup, isUnsymlinkedDescendant(backup, of: repository) {
            if (try? fileManager.removeItem(at: backup)) != nil {
                movedDestinationToBackup = false
            }
        }
    } catch {
        if movedDestinationToBackup,
           isUnsymlinkedDescendant(destination, of: repository),
           isUnsymlinkedDescendant(backup, of: repository),
           !fileManager.fileExists(atPath: destination.path),
           fileManager.fileExists(atPath: backup.path)
        {
            if (try? fileManager.moveItem(at: backup, to: destination)) != nil {
                movedDestinationToBackup = false
            }
        }
        let recovery = movedDestinationToBackup ? " Recovery copy: \(backup.path)" : ""
        throw publicationError("Could not update the public checkout safely: \(error.localizedDescription)\(recovery)")
    }
}

private func validateStagedPublication(_ stage: URL, expectedHash: String) throws {
    var findings: [SkillPublishFinding] = []
    let stagedFiles = try publicationFiles(in: stage, findings: &findings)
    let skillFile = stage.appendingPathComponent("SKILL.md")
    guard isRegularPublicationFile(skillFile),
          let text = try? String(contentsOf: skillFile, encoding: .utf8),
          hasPublishableSkillFrontmatter(text),
          !findings.contains(where: { $0.severity == .blocking }),
          try publicationContentHash(stagedFiles) == expectedHash
    else {
        throw publicationError(
            "The staged skill changed or failed safety checks; the last safe public copy was retained."
        )
    }
    if let scriptInventory = try? MetagentCore.inventorySkillScripts(path: stage.path),
       !scriptInventory.missingReferences.isEmpty
    {
        throw publicationError(
            "The staged skill has a missing bundled script; the last safe public copy was retained."
        )
    }
}

private func publicationFiles(
    in root: URL,
    findings: inout [SkillPublishFinding]
) throws -> [SkillPublicationFile] {
    var files: [SkillPublicationFile] = []
    var totalBytes: Int64 = 0
    try collectPublicationFiles(
        directory: root,
        relativeDirectory: "",
        files: &files,
        totalBytes: &totalBytes,
        findings: &findings
    )
    if totalBytes > Int64(publicationMaximumBundleBytes) {
        findings.append(publicationFinding(
            id: "bundle-too-large",
            message: "The skill bundle is larger than 50 MB.",
            remediation: "Remove generated or unnecessary large files before publishing."
        ))
    }
    return files.sorted { $0.relativePath < $1.relativePath }
}

private func collectPublicationFiles(
    directory: URL,
    relativeDirectory: String,
    files: inout [SkillPublicationFile],
    totalBytes: inout Int64,
    findings: inout [SkillPublishFinding]
) throws {
    let entries = try fileManager.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: [
            .isDirectoryKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
        ],
        options: []
    ).sorted { $0.lastPathComponent < $1.lastPathComponent }

    for entry in entries {
        let name = entry.lastPathComponent
        let relativePath = relativeDirectory.isEmpty
            ? name
            : "\(relativeDirectory)/\(name)"
        if name == ".DS_Store", isRegularPublicationFile(entry) { continue }
        if publicationSkippedNames.contains(name) {
            findings.append(SkillPublishFinding(
                id: "excluded-generated-content:\(relativePath)",
                severity: .warning,
                relativePath: relativePath,
                message: "Generated or repository-local content is excluded from publication.",
                remediation: "No action is needed unless this file is part of the skill."
            ))
            continue
        }
        if isFilesystemSymlink(entry) {
            findings.append(publicationFinding(
                id: "symlink:\(relativePath)",
                relativePath: relativePath,
                message: "Symlinks are not safe publication inputs.",
                remediation: "Replace the link with a bundled regular file or directory."
            ))
            continue
        }
        let values = try entry.resourceValues(forKeys: [
            .isDirectoryKey,
            .isRegularFileKey,
            .fileSizeKey,
        ])
        if values.isDirectory == true {
            try collectPublicationFiles(
                directory: entry,
                relativeDirectory: relativePath,
                files: &files,
                totalBytes: &totalBytes,
                findings: &findings
            )
            continue
        }
        guard values.isRegularFile == true else {
            findings.append(publicationFinding(
                id: "special-file:\(relativePath)",
                relativePath: relativePath,
                message: "Only regular files can be published.",
                remediation: "Remove the special file from the skill bundle."
            ))
            continue
        }
        inspectPublicationFileName(relativePath, findings: &findings)

        let byteCount = Int64(values.fileSize ?? 0)
        totalBytes += byteCount
        if byteCount > Int64(publicationMaximumFileBytes) {
            findings.append(publicationFinding(
                id: "large-file:\(relativePath)",
                relativePath: relativePath,
                message: "A bundled file is larger than 10 MB.",
                remediation: "Remove or replace the large file before publishing."
            ))
        }
        let attributes = try? fileManager.attributesOfItem(atPath: entry.path)
        let permissions = attributes?[.posixPermissions] as? NSNumber
        files.append(SkillPublicationFile(
            relativePath: relativePath,
            sourceURL: entry,
            permissions: permissions,
            byteCount: byteCount
        ))
        inspectPublicationTextFile(entry, relativePath: relativePath, findings: &findings)
    }
}

private func inspectPublicationTextFile(
    _ file: URL,
    relativePath: String,
    findings: inout [SkillPublishFinding]
) {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return }
    defer { try? handle.close() }
    guard let data = try? handle.readToEnd() else { return }
    inspectPublicationContent(data, relativePath: relativePath, findings: &findings)
}

func inspectPublicationFileName(_ relativePath: String, findings: inout [SkillPublishFinding]) {
    let name = relativePath.split(separator: "/").last.map(String.init) ?? relativePath
    let suffix = URL(fileURLWithPath: name).pathExtension.lowercased()
    if isPublicationSecretFileName(name) || publicationSecretExtensions.contains(suffix) {
        findings.append(publicationFinding(
            id: "secret-file:\(relativePath)",
            relativePath: relativePath,
            message: "This file name commonly contains credentials.",
            remediation: "Remove the file and rotate any credential it contained."
        ))
    }
}

func publicationPathIsExcluded(_ relativePath: String) -> Bool {
    relativePath.split(separator: "/").contains { publicationSkippedNames.contains(String($0)) }
}

func inspectPublicationContent(
    _ data: Data,
    relativePath: String,
    findings: inout [SkillPublishFinding]
) {
    let text = String(decoding: data, as: UTF8.self)

    if containsPublicationPersonalPath(text) {
        findings.append(publicationFinding(
            id: "personal-path:\(relativePath)",
            relativePath: relativePath,
            message: "The file contains a user-home path.",
            remediation: "Use ~ in prose, $HOME in scripts, or a native home-directory API."
        ))
    }
    if publicationSecretPatterns.contains(where: {
        text.range(of: $0, options: .regularExpression) != nil
    }) {
        findings.append(publicationFinding(
            id: "secret-literal:\(relativePath)",
            relativePath: relativePath,
            message: "The file appears to contain a credential or private key.",
            remediation: "Remove and rotate the credential; document an environment variable instead."
        ))
    }
}

private func publicationContentHash(_ files: [SkillPublicationFile]) throws -> String {
    var hash = SHA256()
    for file in files {
        let data = try Data(contentsOf: file.sourceURL)
        var pathLength = UInt64(file.relativePath.utf8.count).bigEndian
        var dataLength = UInt64(data.count).bigEndian
        withUnsafeBytes(of: &pathLength) { hash.update(data: Data($0)) }
        hash.update(data: Data(file.relativePath.utf8))
        withUnsafeBytes(of: &dataLength) { hash.update(data: Data($0)) }
        hash.update(data: data)
        var permissions = UInt64(file.permissions?.uint64Value ?? 0).bigEndian
        withUnsafeBytes(of: &permissions) { hash.update(data: Data($0)) }
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

private func publicationDirectoryHash(_ directory: URL) -> String? {
    guard fileManager.fileExists(atPath: directory.path) else { return nil }
    var findings: [SkillPublishFinding] = []
    guard let files = try? publicationFiles(in: directory, findings: &findings),
          findings.isEmpty
    else {
        return nil
    }
    return try? publicationContentHash(files)
}

func hasPublishableSkillFrontmatter(_ text: String) -> Bool {
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
    let lines = normalized.components(separatedBy: "\n")
    guard lines.first == "---",
          let end = lines.dropFirst().firstIndex(of: "---")
    else { return false }
    let frontmatter = Array(lines[1..<end])
    guard let nameIndex = frontmatter.firstIndex(where: {
        $0.range(of: #"^name\s*:"#, options: .regularExpression) != nil
    }), let descriptionIndex = frontmatter.firstIndex(where: {
        $0.range(of: #"^description\s*:"#, options: .regularExpression) != nil
    }) else { return false }
    return hasNonEmptyYAMLValue(frontmatter, at: nameIndex, allowsBlock: false)
        && hasNonEmptyYAMLValue(frontmatter, at: descriptionIndex, allowsBlock: true)
}

private func hasNonEmptyYAMLValue(
    _ lines: [String],
    at index: Int,
    allowsBlock: Bool
) -> Bool {
    guard let colon = lines[index].firstIndex(of: ":") else { return false }
    let rawValue = lines[index][lines[index].index(after: colon)...]
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if rawValue == "|" || rawValue == ">" {
        guard allowsBlock else { return false }
        return lines.dropFirst(index + 1).prefix { line in
            line.first?.isWhitespace == true || line.isEmpty
        }.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    let unquoted = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    return !unquoted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

private func isPublicationSecretFileName(_ name: String) -> Bool {
    let lowercased = name.lowercased()
    if publicationSecretFileNames.contains(lowercased) { return true }
    guard lowercased.hasPrefix(".env.") else { return false }
    return ![".env.example", ".env.sample", ".env.template"].contains(lowercased)
}

private func containsPublicationPersonalPath(_ text: String) -> Bool {
    let home = homeURL().standardizedFileURL.path
    if !home.isEmpty, text.contains(home) { return true }
    let patterns = [
        #"/Users/[A-Za-z0-9._-]+(?:/|(?=[^A-Za-z0-9._-]|$))"#,
        #"/home/[A-Za-z0-9._-]+(?:/|(?=[^A-Za-z0-9._-]|$))"#,
        #"[A-Za-z]:\\Users\\[A-Za-z0-9._-]+(?:\\|(?=[^A-Za-z0-9._-]|$))"#,
    ]
    return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
}

private func pathsOverlap(_ left: URL, _ right: URL) -> Bool {
    let leftPath = left.standardizedFileURL.path
    let rightPath = right.standardizedFileURL.path
    return leftPath == rightPath
        || leftPath.hasPrefix(rightPath + "/")
        || rightPath.hasPrefix(leftPath + "/")
}

private func isRegularPublicationFile(_ url: URL) -> Bool {
    guard !isFilesystemSymlink(url) else { return false }
    return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
}

private func isValidPublicationName(_ value: String) -> Bool {
    value.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?$"#, options: .regularExpression) != nil
}

private func isSafeRelativePublicationPath(_ value: String) -> Bool {
    guard !value.isEmpty, !value.hasPrefix("/"), !value.contains("\\") else { return false }
    let components = value.split(separator: "/", omittingEmptySubsequences: false)
    return components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
}

private func publicationCatalogID(_ repositoryPath: String) -> String {
    Data(SHA256.hash(data: Data(repositoryPath.utf8))).base64EncodedString()
}

private func publicationRecordID(
    sourcePath: String,
    catalogID: String,
    destinationName: String
) -> String {
    let identity = "\(sourcePath)\u{1f}\(catalogID)\u{1f}\(destinationName)"
    return Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
}

private func publicationFinding(
    id: String,
    relativePath: String? = nil,
    message: String,
    remediation: String
) -> SkillPublishFinding {
    SkillPublishFinding(
        id: id,
        severity: .blocking,
        relativePath: relativePath,
        message: message,
        remediation: remediation
    )
}

private func skillPublicationStorePath() -> URL {
    homeURL().appendingPathComponent(
        "Library/Application Support/Metagent/skill-publications-v1.json"
    )
}

private func primaryPublicationSkillsRoot() -> URL {
    homeURL()
        .appendingPathComponent(".agents/skills", isDirectory: true)
        .resolvingSymlinksInPath()
        .standardizedFileURL
}

private func isDirectPublicationSkill(_ source: URL, in allowedRoot: URL?) -> Bool {
    let resolvedSource = source.resolvingSymlinksInPath().standardizedFileURL
    let container = resolvedSource.deletingLastPathComponent()
    if let allowedRoot {
        return container.path == allowedRoot.resolvingSymlinksInPath().standardizedFileURL.path
    }
    if container.path == primaryPublicationSkillsRoot().path { return true }
    return container.lastPathComponent == "skills"
        && container.deletingLastPathComponent().lastPathComponent == ".agents"
}

private func skillPublicationEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
}

private func skillPublicationDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
}

private func publicationError(_ message: String) -> NSError {
    NSError(
        domain: "MetagentSkillPublication",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: message]
    )
}

let publicationMaximumFileBytes = 10 * 1_024 * 1_024
let publicationMaximumBundleBytes = 50 * 1_024 * 1_024

private let publicationSkippedNames: Set<String> = [
    ".DS_Store",
    ".git",
    ".build",
    ".cache",
    "__pycache__",
    "node_modules",
]

private let publicationSecretFileNames: Set<String> = [
    ".env",
    ".env.local",
    ".netrc",
    "id_dsa",
    "id_ed25519",
    "id_rsa",
]

private let publicationSecretExtensions: Set<String> = ["key", "p12", "pfx", "pem"]

private let publicationSecretPatterns = [
    #"-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----"#,
    #"\b(?:AKIA[0-9A-Z]{16}|github_pat_[A-Za-z0-9_]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9_-]{20,})\b"#,
    #"(?i)\b(?:password|secret|token|api[_-]?key)\s*[:=]\s*[\"']?[A-Za-z0-9+/=_-]{20,}"#,
    #"[A-Za-z][A-Za-z0-9+.-]*://[^/\s:@]+:[^@\s/]+@"#,
]

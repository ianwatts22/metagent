import Foundation

extension SkillOriginEvidence {
    static func managed(_ manager: String, _ authority: String, source: String? = nil) -> Self {
        Self(originKind: manager, manager: manager, authority: authority,
             mutability: manager == "unknown" ? "review" : "managed-read-only",
             source: source, sourceType: manager == "external-cli" ? "bundle-signature" : manager)
    }
}

/// One read per collection for inventory. Mutations always construct a fresh view.
struct SkillOwnership {
    let root: URL
    let locks: [String: SkillLockEntry]?
    private let copies: [String: ProjectSkillSyncManifest.Entry]?
    private let dotagents: [String: DotagentsSkillEntry]

    init(root: URL) {
        self.root = root
        locks = try? readProjectSkillLocksValidated(root: root)
        copies = try? projectSkillSources(root)
        dotagents = readDotagentsSkills(root: root)
    }

    func evidence(for directory: URL, scope: String) -> SkillOriginEvidence {
        guard !isProtectedSkillLocation(root), let locks, let copies else { return .managed("unknown", "unverified ownership records") }
        let name = directory.lastPathComponent
        let declaration = dotagents[name].flatMap {
            dotagentsPathSource($0.source, projectRoot: root, resolvesTo: directory) ? nil : $0
        }
        let signature = recognizedExternalSkillEvidence(name: name, path: directory)
        let copy = copies[name]
        let independentInstaller = signature != nil && copy?.matches(directory) != true
        let claims = [locks[name] != nil, declaration != nil, independentInstaller, copy != nil]
        if claims.filter({ $0 }).count > 1 {
            return .managed("unknown", "conflicting managers")
        }
        if let signature, independentInstaller { return signature }
        if let collection = copy?.collection {
            return .managed("metagent", "project sync", source: "~/\(collection.relativePath)/\(name)")
        }
        if isSymlink(directory.appendingPathComponent("SKILL.md")) {
            return .managed("unknown", "linked entry file")
        }
        return canonicalSkillOwnership(scope: scope, skillLock: locks[name], dotagents: declaration)
    }
}

func requireLocalSkill(_ directory: URL, rename: String? = nil, confirmed: Bool) throws {
    let container = directory.deletingLastPathComponent()
    let root = projectRoot(for: container)
    let error = NSError(domain: "MetagentSkillOwnership", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "Review the skill source. Edit an unmanaged .agents/skills bundle you own or create a differently named override."
    ])
    guard confirmed, container.lastPathComponent == "skills", container.deletingLastPathComponent().lastPathComponent == ".agents",
          !isProtectedSkillLocation(root), directory.resolvingSymlinksInPath().path == directory.path,
          isValidSkillName(directory.lastPathComponent) else { throw error }
    let owners = SkillOwnership(root: root)
    guard owners.evidence(for: directory, scope: "project").manager == "local" else { throw error }
    if let rename, rename != directory.lastPathComponent {
        let destination = container.appendingPathComponent(rename)
        guard !isSymlink(destination), owners.evidence(for: destination, scope: "project").manager == "local"
        else { throw error }
    }
}

func isProtectedSkillLocation(_ directory: URL) -> Bool {
    let path = directory.path.lowercased() + "/"
    return ["/plugins/cache/", "/.agents/skills/", "/.codex/skills/", "/.claude/skills/", ".app/contents/"]
        .contains { path.contains($0) }
}

extension SkillInventoryItem {
    var isProviderProjection: Bool {
        ["codex", "claude"].contains(location) && scope != "system"
            && path.hasSuffix("/.\(location)/skills/\(name)") && !symlinkedContainer
    }
}

public extension SkillInventoryItem {
    var editGuidance: String {
        if representation == "projection" { return "Review the linked source at \(canonicalPath) before editing." }
        if manager == "local" {
            return "No installer found. Confirm you own \(canonicalPath) before editing."
        }
        let owner = source ?? (authority == "unknown" ? "the original source" : authority)
        return "Review \(owner). Put local exceptions in the owning AGENTS.md."
    }
}

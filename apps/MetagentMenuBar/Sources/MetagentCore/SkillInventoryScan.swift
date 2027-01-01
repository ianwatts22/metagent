import Foundation
import Darwin
import ImageIO
import SQLite3

struct SkillLock: Decodable {
    var skills: [String: SkillLockEntry]
}

struct SkillLockEntry: Decodable {
    var source: String?
    var sourceType: String?
    var sourceUrl: String?
    var ref: String?
    var skillPath: String?
    var computedHash: String?
    var skillFolderHash: String?
    var pluginName: String?
    var installedAt: String?
    var updatedAt: String?

    private enum CodingKeys: String, CodingKey {
        case source
        case sourceType
        case sourceUrl = "sourceUrl"
        case ref
        case skillPath
        case computedHash
        case skillFolderHash
        case pluginName
        case installedAt
        case updatedAt
    }
}

struct DotagentsSkillEntry {
    var source: String
    var isLocked: Bool
}

struct SkillOriginEvidence {
    var originKind: String
    var manager: String
    var authority: String
    var mutability: String
    var source: String?
    var sourceType: String?
    var sourceURL: String?
    var ref: String?
}

func canonicalSkillOwnership(
    scope: String,
    skillLock: SkillLockEntry?,
    dotagents: DotagentsSkillEntry?
) -> SkillOriginEvidence {
    if let skillLock {
        return SkillOriginEvidence(
            originKind: "npx-skills",
            manager: "skills-cli",
            authority: skillLock.source ?? "upstream-package",
            mutability: "managed-read-only",
            source: nil,
            sourceType: nil,
            sourceURL: nil,
            ref: nil
        )
    }
    if let dotagents {
        let isLocalPath = dotagents.source.hasPrefix("path:")
        return SkillOriginEvidence(
            originKind: isLocalPath ? "dotagents-local" : "dotagents-managed",
            manager: "dotagents",
            authority: dotagents.source,
            mutability: "managed-read-only",
            source: dotagents.source,
            sourceType: dotagents.isLocked ? "dotagents-lock" : "dotagents-config",
            sourceURL: isLocalPath
                ? nil
                : (dotagents.source.contains("://") ? dotagents.source : nil),
            ref: nil
        )
    }
    return SkillOriginEvidence(
        originKind: scope == "global" ? "user-local" : "project-local",
        manager: "local",
        authority: "unknown",
        mutability: "review",
        source: nil,
        sourceType: "local",
        sourceURL: nil,
        ref: nil
    )
}

struct SkillStats {
    var description: String?
    var latestModifiedAt: Date?
    var characterCount = 0
    var wordCount = 0
    var tokenEstimate = 0
    var skillFileCharacterCount = 0
    var skillFileWordCount = 0
    var skillFileTokenEstimate = 0
    var textFileCount = 0
    var referenceFileCount = 0
    var scriptFileCount = 0
    var assetFileCount = 0
    var otherFileCount = 0
    var otherFolderCount = 0
    var hasOpenAIYaml = false
    var hasIconSmall = false
    var hasIconLarge = false
    var hasIconAndLogo = false
    // Keep metadata references relative to the selected representation. A
    // canonical bundle and its projections share contents, not display paths.
    var iconSmallReference: String?
    var iconLargeReference: String?
    var scriptInventory: SkillScriptInventory?
}

struct SkillStatsCache {
    private var values: [String: SkillStats] = [:]
    private let read: (URL) -> SkillStats

    init(read: @escaping (URL) -> SkillStats = skillStats) {
        self.read = read
    }

    mutating func stats(for canonicalPath: String) -> SkillStats {
        if let cached = values[canonicalPath] { return cached }
        // URL-based directory enumeration may reject a symlink at its root.
        // Read the real bundle while keeping representation paths in the item.
        let stats = read(URL(fileURLWithPath: canonicalPath, isDirectory: true))
        values[canonicalPath] = stats
        return stats
    }
}

/// `ignore_projects` hides a folder and everything inside it. An entry that is
/// a scan root, or contains one, hides only that folder: hiding everything
/// under a root you also ask to scan would be contradictory, and that is how a
/// container such as `~/code_projects` stays out of the list while the
/// projects inside it remain. Paths must already be canonical.
public struct ProjectIgnoreRules: ExpressibleByArrayLiteral, Equatable, Sendable {
    private let exact: Set<String>
    private let subtrees: [String]

    /// Every hidden folder, canonical and sorted.
    public var entries: [String] { (Array(exact) + subtrees).sorted() }

    init(_ paths: some Sequence<String>, scanRoots: Set<String>) {
        var exact = Set<String>()
        var subtrees: [String] = []
        for path in Set(paths) {
            if scanRoots.contains(where: { isSameOrDescendant($0, of: path) }) {
                exact.insert(path)
            } else {
                subtrees.append(path)
            }
        }
        self.exact = exact
        self.subtrees = subtrees
    }

    public init(arrayLiteral paths: String...) {
        self.init(paths, scanRoots: [])
    }

    public func hides(_ path: String) -> Bool {
        exact.contains(path) || prunes(path)
    }

    /// Hidden folders whose descendants are hidden too, so discovery can skip
    /// walking them entirely.
    func prunes(_ path: String) -> Bool {
        subtrees.contains { isSameOrDescendant(path, of: $0) }
    }
}

private func isSameOrDescendant(_ path: String, of ancestor: String) -> Bool {
    path == ancestor || path.hasPrefix(ancestor.hasSuffix("/") ? ancestor : ancestor + "/")
}

func discoverProjectRoots(
    root: URL,
    maxDepth: Int,
    ignoreProjects: ProjectIgnoreRules,
    traversalPruneRoots: Set<String>,
    configuredProjectPaths: Set<String> = [],
    allowExplicitWorktree: Bool = false,
    projectRoots: inout Set<String>
) {
    let standardized = root.resolvingSymlinksInPath().standardizedFileURL
    guard fileManager.fileExists(atPath: standardized.path) else { return }
    if !allowExplicitWorktree, isInsideGitLinkedWorktree(standardized) { return }

    var queue: [(URL, Int)] = [(standardized, 0)]
    var visited = Set<String>()

    while let (current, depth) = queue.first {
        queue.removeFirst()
        let path = canonicalProjectPath(current)
        guard visited.insert(path).inserted else { continue }
        guard !traversalPruneRoots.contains(path), !ignoreProjects.prunes(path) else { continue }

        // A linked Git worktree repeats its repository's project-local skills.
        // Treat it as generated workspace state, not as another project. The
        // `.git` file identifies worktrees without running Git for every folder.
        if depth > 0, isGitLinkedWorktree(current) {
            continue
        }

        if let projectRoot = projectRootForSkillContainer(current) {
            if !ignoreProjects.hides(projectRoot) {
                projectRoots.insert(projectRoot)
            }
            continue
        }
        if let projectRoot = projectRootForDotSkillDirectory(current) {
            if !ignoreProjects.hides(projectRoot) {
                projectRoots.insert(projectRoot)
            }
            continue
        }

        if hasKnownSkillContainer(current) || hasProjectMCPConfiguration(current)
            || configuredProjectPaths.contains(path) {
            if !ignoreProjects.hides(path) {
                projectRoots.insert(path)
            }
        }

        guard depth < maxDepth else { continue }
        guard let entries = try? fileManager.contentsOfDirectory(
            at: current,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsPackageDescendants]
        ) else {
            continue
        }

        for entry in entries {
            let name = entry.lastPathComponent
            if let projectRoot = projectRootForSkillContainer(entry) {
                if !ignoreProjects.hides(projectRoot) {
                    projectRoots.insert(projectRoot)
                }
                continue
            }
            if shouldPrune(name: name) {
                continue
            }
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }
            queue.append((entry, depth + 1))
        }
    }
}

// Git metadata works across arbitrary worktree names and locations. Walk the
// ancestors as configured roots can point inside a linked checkout.
func isInsideGitLinkedWorktree(_ root: URL) -> Bool {
    var current = root.resolvingSymlinksInPath().standardizedFileURL
    while current.path != "/" {
        if isGitLinkedWorktree(current) { return true }
        current.deleteLastPathComponent()
    }
    return false
}

func configuredClaudeProjectPaths(home: URL) -> Set<String> {
    let urls = [home.appendingPathComponent(".claude.json"),
                home.appendingPathComponent(".claude/settings.json")]
    return Set(urls.flatMap { url -> [String] in
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let projects = object["projects"] as? [String: Any]
        else { return [] }
        return projects.keys.map { canonicalProjectPath(URL(fileURLWithPath: $0)) }
    })
}

func hasProjectMCPConfiguration(_ root: URL) -> Bool {
    // Plugin distributions also carry .mcp.json, but their installation and
    // project association belong to the plugin inventory.
    if [".claude-plugin/plugin.json", ".codex-plugin/plugin.json"].contains(where: {
        isRegularOrSymlinkedFile(root.appendingPathComponent($0))
    }) { return false }
    return [".mcp.json", ".claude/settings.json", ".claude/settings.local.json", ".codex/config.toml"]
        .contains { isRegularOrSymlinkedFile(root.appendingPathComponent($0)) }
}

func isGitLinkedWorktree(_ root: URL) -> Bool {
    let marker = root.appendingPathComponent(".git")
    guard isRegularOrSymlinkedFile(marker),
          let text = try? String(contentsOf: marker, encoding: .utf8)
    else { return false }

    let prefix = "gitdir:"
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix(prefix) else { return false }
    let value = trimmed.dropFirst(prefix.count)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return false }

    let gitDirectory = resolveGitMetadataPath(String(value), relativeTo: root)
    let commonDirectoryMarker = gitDirectory.appendingPathComponent("commondir")
    let backlinkMarker = gitDirectory.appendingPathComponent("gitdir")
    guard isRegularOrSymlinkedFile(commonDirectoryMarker),
          isRegularOrSymlinkedFile(backlinkMarker),
          let backlink = try? String(contentsOf: backlinkMarker, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
          !backlink.isEmpty
    else { return false }

    return resolveGitMetadataPath(backlink, relativeTo: gitDirectory)
        .resolvingSymlinksInPath().standardizedFileURL
        == marker.resolvingSymlinksInPath().standardizedFileURL
}

private func resolveGitMetadataPath(_ path: String, relativeTo base: URL) -> URL {
    if path.hasPrefix("/") {
        return URL(fileURLWithPath: path).standardizedFileURL
    }
    return base.appendingPathComponent(path).standardizedFileURL
}

func projectRootForSkillContainer(_ url: URL) -> String? {
    guard url.lastPathComponent == "skills" else { return nil }
    let dotDirectory = url.deletingLastPathComponent()
    guard agentDirectoryNames.contains(dotDirectory.lastPathComponent) else {
        return nil
    }
    return canonicalProjectPath(dotDirectory.deletingLastPathComponent())
}

func projectRootForDotSkillDirectory(_ url: URL) -> String? {
    guard agentDirectoryNames.contains(url.lastPathComponent) else {
        return nil
    }
    guard fileManager.fileExists(atPath: url.appendingPathComponent("skills").path) else {
        return nil
    }
    return canonicalProjectPath(url.deletingLastPathComponent())
}

func hasKnownSkillContainer(_ root: URL) -> Bool {
    [
        ".agents/skills",
        ".codex/skills",
        ".claude/skills"
    ].contains { relative in
        fileManager.fileExists(atPath: root.appendingPathComponent(relative).path)
    }
}

func installedCodexPlugins() throws -> [CodexPlugin] {
    try allCodexPlugins().filter { $0.installed && $0.enabled }
}

/// Every plugin `codex plugin list` reports, including disabled ones. The
/// skills scan wants only active plugins; the plugin inventory wants all.
func allCodexPlugins() throws -> [CodexPlugin] {
    let executable = try codexExecutable()
    let result = try runSubprocess(
        executable: executable,
        arguments: ["plugin", "list", "--json"],
        timeout: 30
    )
    let detail = String(data: result.standardError, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    try requireSubprocessSuccess(
        result,
        output: detail,
        domain: "MetagentCodexPlugins",
        timeoutCode: 2,
        timeoutMessage: detail.isEmpty
            ? "codex plugin list timed out after 30 seconds"
            : "codex plugin list timed out: \(detail)",
        failureMessage: "codex plugin list failed"
    )
    return try JSONDecoder().decode(CodexPluginList.self, from: result.standardOutput).installed
        .filter { $0.installed }
}

func codexExecutable() throws -> URL {
    guard let path = firstExecutableCandidate(
        named: "codex",
        environmentOverride: "METAGENT_CODEX",
        extraCandidates: [
            homeURL().appendingPathComponent(".local/bin/codex").path,
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex"
        ]
    ) else {
        throw NSError(domain: "MetagentCodexPlugins", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "codex executable not found; set METAGENT_CODEX to enable plugin inventory"
        ])
    }
    return URL(fileURLWithPath: path)
}

func readCodexPluginSkills(_ plugin: CodexPlugin) -> SkillProject? {
    let home = homeURL()
    let cacheBase = home.appendingPathComponent(".codex/plugins/cache")
    let cacheMarketplaces = plugin.marketplaceName == "openai-curated"
        ? [plugin.marketplaceName, "openai-curated-remote"]
        : [plugin.marketplaceName]
    let cacheRoots = cacheMarketplaces.map {
        cacheBase
            .appendingPathComponent($0)
            .appendingPathComponent(plugin.name)
            .appendingPathComponent(plugin.version)
    }
    let sourceRoot = plugin.source.path.map { URL(fileURLWithPath: $0) }
    let root = cacheRoots.first(where: { fileManager.fileExists(atPath: $0.path) }) ?? sourceRoot
    guard let root else { return nil }
    let representation = root.path.hasPrefix(cacheBase.path + "/") ? "versioned-cache" : "canonical"
    let skillsDir = root.appendingPathComponent("skills")
    guard let entries = skillContainerEntries(at: skillsDir) else { return nil }

    let skills = entries.compactMap { entry -> SkillInventoryItem? in
        guard isDirectoryOrSymlinkedDirectory(entry),
              isRegularOrSymlinkedFile(entry.appendingPathComponent("SKILL.md")),
              isValidSkillName(entry.lastPathComponent)
        else { return nil }
        return makeSkillItem(
            name: entry.lastPathComponent,
            path: entry,
            location: "plugin",
            originKind: "codex-plugin",
            scope: "plugin",
            manager: "codex-plugin",
            authority: plugin.pluginId,
            mutability: "managed-read-only",
            representation: representation,
            canonicalPath: canonicalProjectPath(entry),
            origin: SkillLockEntry(
                source: plugin.pluginId,
                sourceType: "codex-marketplace",
                sourceUrl: nil,
                ref: plugin.version,
                skillPath: nil,
                computedHash: nil,
                skillFolderHash: nil,
                pluginName: plugin.name,
                installedAt: nil,
                updatedAt: nil
            ),
            symlinkedContainer: isSymlink(skillsDir)
        )
    }.sorted()
    guard !skills.isEmpty else { return nil }
    return SkillProject(
        root: canonicalProjectPath(root),
        skillsDir: skillsDir.path,
        validSkills: skills.map(\.name).sorted(),
        skills: skills
    )
}

func readProjectSkills(
    root: URL,
    readStats: @escaping (URL) -> SkillStats = skillStats
) throws -> SkillProject {
    let agentsSkillsDir = root.appendingPathComponent(".agents").appendingPathComponent("skills")
    let ownership = SkillOwnership(root: root)
    let scope = canonicalProjectPath(root) == canonicalProjectPath(homeURL()) ? "global" : "project"
    var validSkills: [String] = []
    var inventory: [SkillInventoryItem] = []
    var invalidSkillDirs: [String] = []
    var hiddenSkillDirs: [String] = []
    // Share bundle reads only during this synchronous scan. A later scan must
    // reread contents, permissions, icons, and symlink targets without relying
    // on modification-time heuristics or a persistent invalidation policy.
    var statsCache = SkillStatsCache(read: readStats)

    readAgentsSkills(
        skillsDir: agentsSkillsDir,
        owners: ownership,
        scope: scope,
        validSkills: &validSkills,
        inventory: &inventory,
        invalidSkillDirs: &invalidSkillDirs,
        hiddenSkillDirs: &hiddenSkillDirs,
        statsCache: &statsCache
    )

    let synced = agentsSkillsDir.appendingPathComponent("synced")
    if !isSymlink(synced), !isSymlink(agentsSkillsDir), !isSymlink(agentsSkillsDir.deletingLastPathComponent()),
       !fileManager.fileExists(atPath: synced.appendingPathComponent("SKILL.md").path) {
        for profile in skillContainerEntries(at: synced) ?? [] where !profile.lastPathComponent.hasPrefix(".")
            && !isSymlink(profile) {
            collectInventorySkills(dir: profile, location: "synced", scope: scope, depth: 0, maxDepth: 0,
                                   symlinkedContainer: false, canonicalAgents: [:],
                                   inventory: &inventory, statsCache: &statsCache)
        }
    }

    let canonicalAgents = Dictionary(
        inventory.lazy
            .filter { $0.location == "agents" }
            .map { ($0.canonicalPath, $0) },
        uniquingKeysWith: { first, _ in first }
    )

    readInventorySkills(
        skillsDir: root.appendingPathComponent(".codex").appendingPathComponent("skills"),
        location: "codex",
        scope: scope,
        canonicalAgents: canonicalAgents,
        inventory: &inventory,
        statsCache: &statsCache
    )
    readInventorySkills(
        skillsDir: root.appendingPathComponent(".claude").appendingPathComponent("skills"),
        location: "claude",
        scope: scope,
        canonicalAgents: canonicalAgents,
        inventory: &inventory,
        statsCache: &statsCache
    )

    return SkillProject(
        root: root.path,
        skillsDir: agentsSkillsDir.path,
        validSkills: validSkills.sorted(),
        skills: inventory.sorted(),
        invalidSkillDirs: invalidSkillDirs.sorted(),
        hiddenSkillDirs: hiddenSkillDirs.sorted()
    )
}

func readAgentsSkills(
    skillsDir: URL,
    owners: SkillOwnership,
    scope: String,
    validSkills: inout [String],
    inventory: inout [SkillInventoryItem],
    invalidSkillDirs: inout [String],
    hiddenSkillDirs: inout [String],
    statsCache: inout SkillStatsCache
) {
    guard let entries = skillContainerEntries(at: skillsDir) else {
        return
    }

    let symlinkedContainer = isSymlink(skillsDir)
        || hasSymlinkedAncestor(of: skillsDir, below: projectRoot(for: skillsDir))

    for entry in entries.sorted(by: { $0.path < $1.path }) {
        guard isDirectoryOrSymlinkedDirectory(entry) else { continue }
        guard isRegularOrSymlinkedFile(entry.appendingPathComponent("SKILL.md")) else { continue }
        let name = entry.lastPathComponent
        if name.hasPrefix(".") {
            hiddenSkillDirs.append(entry.path)
        }
        guard isValidSkillName(name) else {
            invalidSkillDirs.append(entry.path)
            continue
        }

        validSkills.append(name)
        let lockEntry = owners.locks?[name]
        let projection = symlinkedContainer || isSymlink(entry)
        let ownership = owners.evidence(for: entry, scope: scope)
        let canonicalPath = canonicalProjectPath(entry)
        inventory.append(makeSkillItem(
            name: name,
            path: entry,
            location: "agents",
            originKind: ownership.originKind,
            scope: scope,
            manager: ownership.manager,
            authority: ownership.authority,
            mutability: projection ? "managed-read-only" : ownership.mutability,
            representation: projection ? "projection" : "canonical",
            canonicalPath: canonicalPath,
            origin: lockEntry,
            evidence: ownership,
            symlinkedContainer: symlinkedContainer,
            precomputedStats: statsCache.stats(for: canonicalPath)
        ))
    }
}

func readInventorySkills(
    skillsDir: URL,
    location: String,
    scope: String,
    canonicalAgents: [String: SkillInventoryItem],
    inventory: inout [SkillInventoryItem],
    statsCache: inout SkillStatsCache
) {
    guard fileManager.fileExists(atPath: skillsDir.path) else { return }
    collectInventorySkills(
        dir: skillsDir,
        location: location,
        scope: scope,
        depth: 0,
        maxDepth: 2,
        symlinkedContainer: isSymlink(skillsDir)
            || hasSymlinkedAncestor(of: skillsDir, below: projectRoot(for: skillsDir)),
        canonicalAgents: canonicalAgents,
        inventory: &inventory,
        statsCache: &statsCache
    )
}

func collectInventorySkills(
    dir: URL,
    location: String,
    scope: String,
    depth: Int,
    maxDepth: Int,
    symlinkedContainer: Bool,
    canonicalAgents: [String: SkillInventoryItem],
    inventory: inout [SkillInventoryItem],
    statsCache: inout SkillStatsCache
) {
    guard depth <= maxDepth else { return }
    guard let entries = skillContainerEntries(at: dir) else {
        return
    }

    for entry in entries.sorted(by: { $0.path < $1.path }) {
        guard isDirectoryOrSymlinkedDirectory(entry) else { continue }
        if isRegularOrSymlinkedFile(entry.appendingPathComponent("SKILL.md")) {
            let name = entry.lastPathComponent
            guard isValidSkillName(name) else { continue }
            let canonicalPath = canonicalProjectPath(entry)
            let projection = symlinkedContainer || isSymlink(entry)
            let inherited = projection ? canonicalAgents[canonicalPath] : nil
            let isSystem = location == "codex" && entry.path.contains("/.codex/skills/.system/")
            let synced = location == "synced"
            let signature = recognizedExternalSkillEvidence(name: name, path: entry)
            let owner = isSystem || synced ? nil : inherited
            let manager = isSystem ? "codex" : synced ? "synced" : owner?.manager ?? signature?.manager ?? "unknown"
            let authority = isSystem ? "codex-system" : synced ? "profile-sync" : owner?.authority ?? signature?.authority ?? "unknown"
            let originKind = isSystem ? "codex-system" : synced ? "synced-profile" : owner?.originKind ?? signature?.originKind ?? "\(location)-local"
            inventory.append(makeSkillItem(
                name: name,
                path: entry,
                location: location,
                originKind: originKind,
                scope: isSystem ? "system" : scope,
                manager: manager,
                authority: authority,
                mutability: manager == "unknown" && !projection ? "review" : "managed-read-only",
                representation: projection ? "projection" : "canonical",
                canonicalPath: canonicalPath,
                origin: nil,
                symlinkedContainer: symlinkedContainer,
                inherited: owner,
                precomputedStats: statsCache.stats(for: canonicalPath)
            ))
            continue
        }

        guard depth < maxDepth, !shouldPruneSkillContainer(name: entry.lastPathComponent) else {
            continue
        }
        collectInventorySkills(
            dir: entry,
            location: location,
            scope: scope,
            depth: depth + 1,
            maxDepth: maxDepth,
            symlinkedContainer: symlinkedContainer || isSymlink(entry),
            canonicalAgents: canonicalAgents,
            inventory: &inventory,
            statsCache: &statsCache
        )
    }
}

func makeSkillItem(
    name: String,
    path: URL,
    location: String,
    originKind: String,
    scope: String,
    manager: String,
    authority: String,
    mutability: String,
    representation: String,
    canonicalPath: String,
    origin: SkillLockEntry?,
    evidence: SkillOriginEvidence? = nil,
    symlinkedContainer: Bool,
    inherited: SkillInventoryItem? = nil,
    precomputedStats: SkillStats? = nil
) -> SkillInventoryItem {
    let stats = precomputedStats ?? skillStats(path)
    let resolvedOriginKind = evidence?.originKind ?? originKind
    return SkillInventoryItem(
        name: name,
        description: stats.description,
        path: path.path,
        location: location,
        locationLabel: ".\(location)",
        originKind: resolvedOriginKind,
        scope: scope,
        manager: evidence?.manager ?? manager,
        authority: evidence?.authority ?? authority,
        mutability: representation == "projection"
            ? "managed-read-only"
            : (evidence?.mutability ?? mutability),
        representation: representation,
        canonicalPath: canonicalPath,
        source: evidence?.source ?? origin?.source ?? inherited?.source,
        sourceType: evidence?.sourceType ?? origin?.sourceType ?? inherited?.sourceType,
        sourceURL: evidence?.sourceURL ?? origin?.sourceUrl ?? inherited?.sourceURL,
        ref: evidence?.ref ?? origin?.ref ?? inherited?.ref,
        installedAt: origin?.installedAt ?? inherited?.installedAt,
        updatedAt: (MetagentCore.skillUpdateDate(origin?.updatedAt) != nil ? origin?.updatedAt : nil)
            ?? (MetagentCore.skillUpdateDate(inherited?.updatedAt) != nil ? inherited?.updatedAt : nil)
            ?? stats.latestModifiedAt.map { iso8601Formatter.string(from: $0) },
        symlinkedContainer: symlinkedContainer,
        folderKind: folderKind(
            path: path,
            location: location,
            originKind: resolvedOriginKind,
            representation: representation,
            symlinkedContainer: symlinkedContainer
        ),
        characterCount: stats.characterCount,
        wordCount: stats.wordCount,
        tokenEstimate: stats.tokenEstimate,
        skillFileCharacterCount: stats.skillFileCharacterCount,
        skillFileWordCount: stats.skillFileWordCount,
        skillFileTokenEstimate: stats.skillFileTokenEstimate,
        textFileCount: stats.textFileCount,
        referenceFileCount: stats.referenceFileCount,
        scriptFileCount: stats.scriptFileCount,
        assetFileCount: stats.assetFileCount,
        otherFileCount: stats.otherFileCount,
        otherFolderCount: stats.otherFolderCount,
        hasOpenAIYaml: stats.hasOpenAIYaml,
        hasIconSmall: stats.hasIconSmall,
        hasIconLarge: stats.hasIconLarge,
        hasIconAndLogo: stats.hasIconAndLogo,
        iconSmallPath: stats.iconSmallReference.map { path.appendingPathComponent($0).standardizedFileURL.path },
        iconLargePath: stats.iconLargeReference.map { path.appendingPathComponent($0).standardizedFileURL.path },
        scriptInventory: stats.scriptInventory
    )
}

func recognizedExternalSkillEvidence(
    name: String,
    path: URL
) -> SkillOriginEvidence? {
    let skillPath = path.appendingPathComponent("SKILL.md")
    let marker = path.appendingPathComponent(".ardia-skill")
    if fileManager.fileExists(atPath: marker.path) || isSymlink(marker) {
        return .managed("external-cli", "Ardia")
    }
    if name.lowercased() == "rex", let text = try? String(contentsOf: skillPath, encoding: .utf8),
       text.contains("rex-stub:") || text.contains("rex skill setup") {
        return .managed("external-cli", "Rex")
    }
    guard name == "impeccable",
          fileManager.fileExists(atPath: path.appendingPathComponent("scripts/context.mjs").path),
          fileManager.fileExists(atPath: path.appendingPathComponent("reference/hooks.md").path),
          let text = try? String(contentsOf: skillPath, encoding: .utf8),
          text.contains(".agents/skills/impeccable/scripts/")
    else {
        return nil
    }
    let version = frontmatterScalar(key: "version", text: text)
    return SkillOriginEvidence(
        originKind: "external-cli",
        manager: "external-cli",
        authority: "Impeccable CLI",
        mutability: "managed-read-only",
        source: "pbakaus/impeccable",
        sourceType: "bundle-signature",
        sourceURL: "https://github.com/pbakaus/impeccable",
        ref: version
    )
}

func frontmatterScalar(key: String, text: String) -> String? {
    let prefix = "\(key):"
    for line in text.components(separatedBy: .newlines).prefix(40) {
        guard line.first?.isWhitespace != true,
              line.trimmingCharacters(in: .whitespaces).hasPrefix(prefix)
        else { continue }
        let rawValue = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        let value = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return value.isEmpty ? nil : value
    }
    return nil
}

func skillStats(_ skillDir: URL) -> SkillStats {
    let directory = skillDir.resolvingSymlinksInPath().standardizedFileURL
    var stats = SkillStats()
    var otherFolders = Set<String>()
    var scriptReferences = SkillScriptReferenceIndex()
    readOpenAIYaml(skillDir: directory, stats: &stats)
    collectSkillStats(
        root: directory, dir: directory, stats: &stats, otherFolders: &otherFolders,
        scriptReferences: &scriptReferences
    )
    stats.scriptInventory = scanSkillScripts(in: directory, references: scriptReferences)
    stats.scriptFileCount = stats.scriptInventory?.scripts.count ?? stats.scriptFileCount
    stats.tokenEstimate = estimateTokens(stats.characterCount)
    stats.skillFileTokenEstimate = estimateTokens(stats.skillFileCharacterCount)
    stats.otherFolderCount = otherFolders.count
    stats.hasIconAndLogo = stats.hasIconSmall && stats.hasIconLarge
    return stats
}

func collectSkillStats(
    root: URL, dir: URL, relativeDirectory: String = "", stats: inout SkillStats,
    otherFolders: inout Set<String>, scriptReferences: inout SkillScriptReferenceIndex
) {
    guard let entries = try? fileManager.contentsOfDirectory(
        at: dir,
        includingPropertiesForKeys: [
            .isDirectoryKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .contentModificationDateKey,
            .fileSizeKey,
        ],
        options: [.skipsPackageDescendants]
    ) else {
        return
    }

    for entry in entries {
        let relativePath = relativeDirectory.isEmpty
            ? entry.lastPathComponent
            : "\(relativeDirectory)/\(entry.lastPathComponent)"
        if isDirectoryOrSymlinkedDirectory(entry) {
            guard !isSymlink(entry) else { continue }
            guard !shouldPrune(name: entry.lastPathComponent) else { continue }
            collectSkillStats(
                root: root, dir: entry, relativeDirectory: relativePath, stats: &stats,
                otherFolders: &otherFolders, scriptReferences: &scriptReferences
            )
            continue
        }

        guard isRegularOrSymlinkedFile(entry) else { continue }
        if isFilesystemSymlink(entry) {
            categorizeSkillFile(root: root, path: entry, stats: &stats, otherFolders: &otherFolders)
            continue
        }
        if let modifiedAt = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           MetagentCore.validSkillUpdateDate(modifiedAt) != nil,
           stats.latestModifiedAt == nil || modifiedAt > stats.latestModifiedAt!
        {
            stats.latestModifiedAt = modifiedAt
        }
        categorizeSkillFile(root: root, path: entry, stats: &stats, otherFolders: &otherFolders)
        let isText = isSkillTextFile(entry)
        let isReferenceSource = isSkillScriptReferenceSource(entry)
            && ((try? entry.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) <= 1_048_576
        guard isText || isReferenceSource else { continue }
        guard let text = try? String(contentsOf: entry, encoding: .utf8) else { continue }
        // Reuse this scan's decoded text, not a persistent cache. Runtime-only
        // sources (for example Ruby) still contribute references but not text
        // statistics. References keep their byte-size cap and reject symlinks.
        if isReferenceSource {
            for reference in explicitSkillScriptPaths(in: text) {
                scriptReferences.add(scriptPath: reference, sourcePath: relativePath)
            }
        }
        guard isText else { continue }
        let (characters, words) = skillTextCounts(text)
        stats.textFileCount += 1
        stats.characterCount += characters
        stats.wordCount += words

        if entry.standardizedFileURL == root.appendingPathComponent("SKILL.md").standardizedFileURL {
            stats.description = skillDescription(from: text)
            stats.skillFileCharacterCount += characters
            stats.skillFileWordCount += words
        }
    }
}

func skillTextCounts(_ text: String) -> (characters: Int, words: Int) {
    var characters = 0
    var words = 0
    var inWord = false
    var previousWasCR = false
    for byte in text.utf8 {
        // ASCII has one byte per Character, except the CRLF grapheme. Any
        // non-ASCII input uses Swift's complete grapheme/whitespace rules.
        guard byte < 128 else { return unicodeSkillTextCounts(text) }
        if byte != 10 || !previousWasCR { characters += 1 }
        let whitespace = byte == 32 || (9...13).contains(byte)
        if !whitespace, !inWord { words += 1 }
        inWord = !whitespace
        previousWasCR = byte == 13
    }
    return (characters, words)
}

private func unicodeSkillTextCounts(_ text: String) -> (characters: Int, words: Int) {
    var characters = 0
    var words = 0
    var inWord = false
    for character in text {
        characters += 1
        let whitespace = character.isWhitespace
        if !whitespace, !inWord { words += 1 }
        inWord = !whitespace
    }
    return (characters, words)
}

func skillDescription(from skillText: String) -> String? {
    let lines = skillText.components(separatedBy: .newlines)
    guard lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) == "---" else { return nil }
    guard let closingIndex = lines.dropFirst().firstIndex(where: {
        $0.trimmingCharacters(in: .whitespacesAndNewlines) == "---"
    }) else { return nil }

    let frontmatter = Array(lines[1..<closingIndex])
    guard let descriptionIndex = frontmatter.firstIndex(where: {
        $0.trimmingCharacters(in: .whitespaces).hasPrefix("description:")
    }) else { return nil }

    let line = frontmatter[descriptionIndex].trimmingCharacters(in: .whitespaces)
    let rawValue = String(line.dropFirst("description:".count)).trimmingCharacters(in: .whitespaces)
    if !["|", "|-", "|+", ">", ">-", ">+"].contains(rawValue) {
        guard let value = decodedYAMLScalar(rawValue) else { return nil }
        return value.isEmpty ? nil : value
    }

    let continuation = frontmatter.dropFirst(descriptionIndex + 1)
        .prefix { line in
            line.first?.isWhitespace == true || line.trimmingCharacters(in: .whitespaces).isEmpty
        }
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    guard !continuation.isEmpty else { return nil }
    return continuation.joined(separator: rawValue.hasPrefix(">") ? " " : "\n")
}

func categorizeSkillFile(
    root: URL,
    path: URL,
    stats: inout SkillStats,
    otherFolders: inout Set<String>
) {
    guard let topLevel = topLevelComponent(root: root, path: path) else { return }
    switch topLevel {
    case "SKILL.md":
        return
    case "references":
        stats.referenceFileCount += 1
    case "scripts":
        stats.scriptFileCount += 1
    case "assets":
        stats.assetFileCount += 1
    case "agents" where path.lastPathComponent == "openai.yaml":
        return
    default:
        stats.otherFileCount += 1
        if topLevel != "agents", path.deletingLastPathComponent() != root {
            otherFolders.insert(topLevel)
        }
    }
}

func topLevelComponent(root: URL, path: URL) -> String? {
    let rootComponents = root.standardizedFileURL.pathComponents
    let pathComponents = path.standardizedFileURL.pathComponents
    guard pathComponents.count > rootComponents.count else { return nil }
    return pathComponents[rootComponents.count]
}

func readOpenAIYaml(skillDir: URL, stats: inout SkillStats) {
    let path = skillDir.appendingPathComponent("agents").appendingPathComponent("openai.yaml")
    guard let text = try? String(contentsOf: path, encoding: .utf8) else { return }
    stats.hasOpenAIYaml = true
    stats.iconSmallReference = yamlInterfaceValue(key: "icon_small", text: text)
    stats.iconLargeReference = yamlInterfaceValue(key: "icon_large", text: text)
    stats.hasIconSmall = stats.iconSmallReference != nil
    stats.hasIconLarge = stats.iconLargeReference != nil
}

func yamlInterfaceValue(key: String, text: String) -> String? {
    let lines = text.components(separatedBy: .newlines)
    guard let interfaceIndex = lines.firstIndex(where: {
        $0.trimmingCharacters(in: .whitespaces) == "interface:"
    }) else { return nil }
    let range = yamlMappingRange(lines: lines, parentIndex: interfaceIndex)
    let childIndent = range.compactMap { index -> Int? in
        let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        return yamlIndent(lines[index])
    }.min()
    guard let childIndent else { return nil }
    let prefix = "\(key):"
    for index in range where yamlIndent(lines[index]) == childIndent {
        let line = lines[index]
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(prefix) else { continue }
        let value = String(trimmed.dropFirst(prefix.count))
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return value.isEmpty ? nil : value
    }
    return nil
}

func upsertSkillIconMetadata(_ text: String, iconPath: String) -> String {
    var lines = text.components(separatedBy: .newlines)
    if lines.last == "" { lines.removeLast() }
    var foundSmall = false
    var foundLarge = false
    let interfaceIndex = lines.firstIndex { $0.trimmingCharacters(in: .whitespaces) == "interface:" }
    let interfaceIndent = interfaceIndex.map { yamlIndent(lines[$0]) } ?? 0
    let interfaceRange = interfaceIndex.map { yamlMappingRange(lines: lines, parentIndex: $0) }
    let childIndent = interfaceRange.flatMap { range in
        range.compactMap { index -> Int? in
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
            return yamlIndent(lines[index])
        }.min()
    } ?? (interfaceIndent + 2)

    if let interfaceRange {
        for index in interfaceRange where yamlIndent(lines[index]) == childIndent {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            let indent = String(repeating: " ", count: childIndent)
            if trimmed.hasPrefix("icon_small:") {
                lines[index] = "\(indent)icon_small: \(iconPath)"
                foundSmall = true
            } else if trimmed.hasPrefix("icon_large:") {
                lines[index] = "\(indent)icon_large: \(iconPath)"
                foundLarge = true
            }
        }
    }

    if !foundSmall || !foundLarge {
        if let interfaceIndex {
            let indent = String(repeating: " ", count: childIndent)
            var additions: [String] = []
            if !foundSmall { additions.append("\(indent)icon_small: \(iconPath)") }
            if !foundLarge { additions.append("\(indent)icon_large: \(iconPath)") }
            lines.insert(contentsOf: additions, at: interfaceIndex + 1)
        } else {
            if !lines.isEmpty { lines.append("") }
            lines.append("interface:")
            lines.append("  icon_small: \(iconPath)")
            lines.append("  icon_large: \(iconPath)")
        }
    }
    return lines.joined(separator: "\n") + "\n"
}

func yamlMappingRange(lines: [String], parentIndex: Int) -> Range<Int> {
    let parentIndent = yamlIndent(lines[parentIndex])
    var end = lines.endIndex
    for index in lines.index(after: parentIndex)..<lines.endIndex {
        let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
        if yamlIndent(lines[index]) <= parentIndent {
            end = index
            break
        }
    }
    return lines.index(after: parentIndex)..<end
}

func yamlIndent(_ line: String) -> Int {
    line.prefix { $0 == " " }.count
}

func safeSkillIconWriteTargets(skill: URL, directories: [URL], files: [URL]) -> Bool {
    let root = skill.standardizedFileURL.path
    let descendants = root + "/"
    for directory in directories {
        guard !isSymlink(directory) else { return false }
        let resolvedParent = directory.deletingLastPathComponent()
            .resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedParent == root || resolvedParent.hasPrefix(descendants) else { return false }
    }
    for file in files {
        guard !isSymlink(file) else { return false }
        let resolvedParent = file.deletingLastPathComponent()
            .resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedParent == root || resolvedParent.hasPrefix(descendants) else { return false }
    }
    return true
}

func estimateTokens(_ characterCount: Int) -> Int {
    (characterCount + 3) / 4
}

func folderKind(
    path: URL,
    location: String,
    originKind: String,
    representation: String,
    symlinkedContainer: Bool
) -> String {
    if symlinkedContainer || isSymlink(path) {
        return "symlinked"
    }
    if originKind == "codex-system" {
        return "system"
    }
    if location == "agents", originKind == "npx-skills" {
        return "npx-installed"
    }
    if location == "agents", originKind.hasPrefix("dotagents") {
        return originKind
    }
    if ["external-cli", "synced-profile", "metagent", "unknown"].contains(originKind) {
        return originKind
    }
    if location == "agents", originKind.hasSuffix("-local") {
        return originKind
    }
    if location == "agents" {
        return "unmanaged"
    }
    if location == "codex" {
        return "codex-local"
    }
    if location == "claude" {
        return "claude-local"
    }
    if location == "plugin" {
        return representation
    }
    return "unknown"
}

func readSkillLock(_ path: URL) -> [String: SkillLockEntry] {
    guard let data = try? Data(contentsOf: path) else { return [:] }
    return (try? JSONDecoder().decode(SkillLock.self, from: data).skills) ?? [:]
}

func readDotagentsSkills(root: URL) -> [String: DotagentsSkillEntry] {
    let base = canonicalProjectPath(root) == canonicalProjectPath(homeURL())
        ? root.appendingPathComponent(".agents")
        : root
    var entries = parseDotagentsConfig(base.appendingPathComponent("agents.toml"))
    for (name, locked) in parseDotagentsLock(base.appendingPathComponent("agents.lock")) {
        entries[name] = locked
    }
    return entries
}

func parseDotagentsConfig(_ path: URL) -> [String: DotagentsSkillEntry] {
    guard let text = try? String(contentsOf: path, encoding: .utf8) else { return [:] }
    var entries: [String: DotagentsSkillEntry] = [:]
    var name: String?
    var source: String?
    var inSkill = false

    func flush() {
        guard let name, let source else { return }
        entries[name] = DotagentsSkillEntry(source: source, isLocked: false)
    }

    for rawLine in text.components(separatedBy: .newlines) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        let header = tomlHeaderWithoutComment(line)
        if header == "[[skills]]" {
            flush()
            name = nil
            source = nil
            inSkill = true
        } else if header.hasPrefix("[") {
            flush()
            name = nil
            source = nil
            inSkill = false
        } else if inSkill, line.hasPrefix("name"), let value = tomlStringValue(line) {
            name = value
        } else if inSkill, line.hasPrefix("source"), let value = tomlStringValue(line) {
            source = value
        }
    }
    flush()
    return entries
}

func parseDotagentsLock(_ path: URL) -> [String: DotagentsSkillEntry] {
    guard let text = try? String(contentsOf: path, encoding: .utf8) else { return [:] }
    var entries: [String: DotagentsSkillEntry] = [:]
    var name: String?
    for rawLine in text.components(separatedBy: .newlines) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        let header = tomlHeaderWithoutComment(line)
        if header.hasPrefix("[skills."), header.hasSuffix("]") {
            name = String(header.dropFirst(8).dropLast())
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        } else if header.hasPrefix("[") {
            name = nil
        } else if line.hasPrefix("source"), let name, let source = tomlStringValue(line) {
            entries[name] = DotagentsSkillEntry(source: source, isLocked: true)
        }
    }
    return entries
}

func tomlHeaderWithoutComment(_ line: String) -> String {
    String(line.prefix { $0 != "#" }).trimmingCharacters(in: .whitespaces)
}

func tomlStringValue(_ line: String) -> String? {
    guard let equals = line.firstIndex(of: "=") else { return nil }
    let rawValue = line[line.index(after: equals)...]
        .trimmingCharacters(in: .whitespaces)
    guard let quote = rawValue.first, quote == "\"" || quote == "'" else {
        let value = String(rawValue.prefix { $0 != "#" })
            .trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
    var escaped = false
    var closingQuote: String.Index?
    for index in rawValue.indices.dropFirst() {
        let character = rawValue[index]
        if quote == "\"", character == "\\", !escaped {
            escaped = true
            continue
        }
        if character == quote, !escaped {
            closingQuote = index
            break
        }
        escaped = false
    }
    guard let closingQuote else { return nil }
    let value = String(rawValue[rawValue.index(after: rawValue.startIndex)..<closingQuote])
    return value.isEmpty ? nil : value
}

func dotagentsPathSource(
    _ source: String?,
    projectRoot: URL,
    resolvesTo expectedSkill: URL
) -> Bool {
    guard let source, source.hasPrefix("path:") else { return false }
    let rawPath = String(source.dropFirst("path:".count))
    guard !rawPath.isEmpty else { return false }
    let base = canonicalProjectPath(projectRoot) == canonicalProjectPath(homeURL())
        ? projectRoot.appendingPathComponent(".agents")
        : projectRoot
    let sourceURL = rawPath.hasPrefix("/")
        ? URL(fileURLWithPath: rawPath)
        : base.appendingPathComponent(rawPath)
    return sourceURL.standardizedFileURL.path == expectedSkill.standardizedFileURL.path
}

func hasProjectInventorySurface(_ project: SkillProject) -> Bool {
    !project.validSkills.isEmpty
        || !project.skills.isEmpty
        || !project.invalidSkillDirs.isEmpty
        || !project.hiddenSkillDirs.isEmpty
}

func hasCanonicalSkillsSurface(_ project: SkillProject) -> Bool {
    !project.validSkills.isEmpty
        || !project.invalidSkillDirs.isEmpty
        || !project.hiddenSkillDirs.isEmpty
}

func hasObsoleteCodexProjections(_ project: SkillProject) -> Bool {
    !obsoleteCodexProjectionURLs(project).isEmpty
}

func obsoleteCodexProjectionURLs(_ project: SkillProject) -> [URL] {
    let projectRoot = URL(fileURLWithPath: project.root).standardizedFileURL
    let canonicalAgentPaths = Set(project.skills.lazy
        .filter { $0.location == "agents" && $0.manager == "local" && $0.representation == "canonical" }
        .map(\.canonicalPath))
    return project.skills.compactMap { skill in
        guard skill.location == "codex", skill.scope != "system",
              skill.representation == "projection",
              !skill.symlinkedContainer,
              canonicalAgentPaths.contains(skill.canonicalPath)
        else { return nil }
        let url = URL(fileURLWithPath: skill.path)
        return isSymlink(url) && !hasSymlinkedAncestor(of: url, below: projectRoot) ? url : nil
    }
}

final class SkillInventoryCache {
    private let path: URL

    init(path: URL? = nil) throws {
        self.path = path ?? homeURL()
            .appendingPathComponent("Library")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("Metagent")
            .appendingPathComponent("inventory.sqlite")
        try fileManager.createDirectory(at: self.path.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    func save(_ report: SkillScanReport) throws {
        let data = try JSONEncoder().encode(report)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        try withPreparedDatabase { db in
            try exec(db, "DELETE FROM inventory_snapshots WHERE id = 1;")
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "INSERT INTO inventory_snapshots (id, updated_at, json) VALUES (1, datetime('now'), ?);",
                -1,
                &statement,
                nil
            ) == SQLITE_OK else {
                throw cacheError(db, "prepare insert")
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, json, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw cacheError(db, "insert snapshot")
            }
        }
    }

    func load() throws -> SkillScanReport? {
        try withPreparedDatabase { db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "SELECT json FROM inventory_snapshots WHERE id = 1;",
                -1,
                &statement,
                nil
            ) == SQLITE_OK else {
                throw cacheError(db, "prepare select")
            }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            guard let text = sqlite3_column_text(statement, 0) else { return nil }
            let json = String(cString: text)
            return try JSONDecoder().decode(SkillScanReport.self, from: Data(json.utf8))
        }
    }

    /// Opens the cache, ensures the snapshot table exists, and closes it again
    /// once `work` returns.
    private func withPreparedDatabase<T>(_ work: (OpaquePointer?) throws -> T) throws -> T {
        var db: OpaquePointer?
        try open(&db)
        defer { sqlite3_close(db) }
        try exec(db, """
        CREATE TABLE IF NOT EXISTS inventory_snapshots (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            updated_at TEXT NOT NULL,
            json TEXT NOT NULL
        );
        """)
        return try work(db)
    }

    private func open(_ db: inout OpaquePointer?) throws {
        guard sqlite3_open(path.path, &db) == SQLITE_OK else {
            throw cacheError(db, "open \(path.path)")
        }
    }

    private func exec(_ db: OpaquePointer?, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw cacheError(db, "exec")
        }
    }

    private func cacheError(_ db: OpaquePointer?, _ action: String) -> NSError {
        let message = db.flatMap { sqlite3_errmsg($0) }.map(String.init(cString:)) ?? "unknown sqlite error"
        return NSError(domain: "MetagentSQLite", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "\(action): \(message)"
        ])
    }
}

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

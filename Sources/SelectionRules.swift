import Foundation

struct ScanLocation: Codable, Equatable, Identifiable, Sendable {
    let path: String
    let isApplication: Bool
    var id: String { path }

    init(_ path: String, paths: Paths) throws {
        guard Self.permitted(path, paths: paths), Identity.read(path)?.isDirectory == true else {
            throw CleanupError("请选择独立的应用程序或存放应用的文件夹")
        }
        let isApplication = path.lowercased().hasSuffix(".app")
        if isApplication && AppIndex(paths: paths).readApplication(path) == nil {
            throw CleanupError("无法识别此应用的 Bundle ID")
        }
        self.path = path
        self.isApplication = isApplication
    }

    static func permitted(_ path: String, paths: Paths) -> Bool {
        let allowed = [paths.home + "/", "/Users/Shared/", "/Applications/", "/Volumes/"]
        guard allowed.contains(where: { path.hasPrefix($0) }), canonicalLocation(path),
              !inside(path, paths.home + "/Library"), !inside(path, paths.home + "/.Trash") else { return false }
        return !parent(path).split(separator: "/").contains { $0.lowercased().hasSuffix(".app") }
    }
}

struct CleanupPreferences: Codable, Sendable {
    var protectedBundles: Set<String> = []
    var protectedPaths: Set<String> = []
    var scanLocations: [ScanLocation] = []
    var projectDirectories: [String]?
    var projects: [String] { projectDirectories ?? [] }

    func reason(for path: String, bundles: [String]) -> String? {
        if !protectedBundles.isDisjoint(with: bundles) { return "应用已加入保护名单" }
        let target = comparableLocalPath(path).lowercased().precomposedStringWithCanonicalMapping
        if protectedPaths.contains(where: {
            let protected = comparableLocalPath($0).lowercased().precomposedStringWithCanonicalMapping
            return inside(target, protected) || inside(protected, target)
        }) {
            return "路径或其中的文件已加入保护名单"
        }
        return nil
    }
}

enum PreferenceChange: Sendable {
    case protectApp(String), unprotectApp(String)
    case protectPath(String), unprotectPath(String)
    case addLocations([String]), removeLocation(String)
    case inspectTrash
    case addProjects([String]), removeProject(String)
}

struct CandidateRoot: Codable, Equatable, Sendable {
    let path: String
    let identity: Identity
}

extension Candidate {
    var canExpand: Bool { identity.isDirectory && kind != .app && kind != .system && blocked == nil }

    func children() throws -> [Candidate] {
        let anchor = root ?? CandidateRoot(path: path, identity: identity)
        guard canExpand, canonicalLocation(path), Identity.read(path) == identity,
              Identity.read(anchor.path) == anchor.identity,
              let mounts = mountPoints(), !intersectsMount(path, mounts: mounts) else {
            throw CleanupError("此目录的归属、身份或挂载状态无法核实")
        }
        let names = try files.contentsOfDirectory(atPath: path).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        return names.compactMap { name in
            let child = path + "/" + name
            guard let entry = Identity.read(child) else { return nil }
            let blocked = entry.isLink ? "符号链接 · 仅供查看"
                : entry.device != anchor.identity.device || intersectsMount(child, mounts: mounts)
                    ? "挂载位置 · 仅供查看" : nil
            let date = try? url(child).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return Candidate(path: child, kind: kind, basis: "归属目录 · " + anchor.path,
                             identity: entry, blocked: blocked, modifiedAt: date, root: anchor)
        }
    }

    func stillMatches() -> Bool {
        guard canonicalLocation(path), Identity.read(path) == identity, !identity.isLink else { return false }
        guard let root else { return true }
        return path != root.path && inside(path, root.path) && identity.device == root.identity.device
            && canonicalLocation(root.path) && Identity.read(root.path) == root.identity
    }
}

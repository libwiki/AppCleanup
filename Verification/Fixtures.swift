import AppKit
import Foundation

enum Fixtures {
    static func root() throws -> Paths {
        let base = files.temporaryDirectory.resolvingSymlinksInPath()
        let root = base.appendingPathComponent("AppCleanup-Verification-" + UUID().uuidString).path
        let paths = Paths(home: root, appRoots: [root + "/Applications"], systemRoots: [],
                          store: root + "/Audit", inspectHost: false)
        for path in paths.appRoots + [paths.home + "/.Trash", paths.store] {
            try files.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: nil)
        }
        return paths
    }

    @discardableResult
    static func app(_ name: String, id: String, paths: Paths) throws -> String {
        let path = paths.appRoots[0] + "/" + name + ".app"
        let contents = path + "/Contents"
        try files.createDirectory(atPath: contents, withIntermediateDirectories: true, attributes: nil)
        let meta = ["CFBundleIdentifier": id, "CFBundleName": name, "CFBundleDisplayName": name,
                    "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0"]
        try PropertyListSerialization.data(fromPropertyList: meta, format: .xml, options: 0)
            .write(to: url(contents + "/Info.plist"))
        return path
    }

    @discardableResult
    static func file(_ path: String, size: Int = 8192) throws -> String {
        try files.createDirectory(atPath: parent(path), withIntermediateDirectories: true, attributes: nil)
        try Data(repeating: 0x53, count: size).write(to: url(path))
        return path
    }

    static func engine(_ paths: Paths, clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                       afterMove: @escaping @Sendable () -> Void = {},
                       usage: @escaping @Sendable () throws -> Usage = { Usage() },
                       resetPrivacy: (@Sendable (String) throws -> Void)? = nil,
                       beforeMove: @escaping @Sendable (String) throws -> Void = { _ in }) -> CleanupEngine {
        CleanupEngine(paths: paths, inspectUsage: usage, monotonicTime: clock, trash: { path in
            try beforeMove(path)
            let destination = paths.home + "/.Trash/" + UUID().uuidString + "-" + leaf(path)
            try files.moveItem(at: url(path), to: url(destination))
            afterMove()
            return destination
        }, resetPrivacy: resetPrivacy)
    }

    static func preview(includeLargeFiles: Bool = false, includePermissionContainer: Bool = false) throws -> Paths {
        let paths = try root()
        let name = "示例浏览器", bundle = "local.example.browser"
        let app = try app(name, id: bundle, paths: paths)
        _ = try self.app("示例编辑器", id: "local.example.editor", paths: paths)
        try file(paths.library("Caches/" + bundle + "/演示缓存"), size: 2_048_000)
        try file(paths.library("Logs/" + bundle + "/演示日志"), size: 262_144)
        try file(paths.library("Application Support/" + bundle + "/演示资料"), size: 4_194_304)
        try file(paths.library("Preferences/" + bundle + ".plist"))
        if includePermissionContainer {
            try file(paths.library("Containers/" + bundle + "/Data/测试资料"))
        }
        try file(paths.library("Caches/local.example.editor/示例文档"))
        try file(paths.library("Caches/local.retired.inferred/示例缓存"))
        try file(paths.library("Preferences/local.retired.inferred.plist"))
        try file(paths.library("HTTPStorages/local.retired.inferred/示例记录"))
        let project = paths.home + "/示例工程"
        try file(project + "/target/debug/测试程序", size: 4_194_304)
        try file(project + "/storage/evidence/记录", size: 1_048_576)
        try file(project + "/storage/logs/worker.log", size: 131_072)
        if includeLargeFiles {
            let block = Data(repeating: 0x53, count: 1_000_000)
            for (name, count) in [("disk.vmdk", 245), ("backup.sql.gz", 225), ("build-artifacts.zip", 210)] {
                let path = try file(paths.home + "/Downloads/" + name, size: 0)
                let output = try FileHandle(forWritingTo: url(path))
                defer { try? output.close() }
                for _ in 0..<count { try output.write(contentsOf: block) }
            }
        }
        var journal = Journal()
        var preferences = CleanupPreferences()
        preferences.projectDirectories = [project]
        journal.settings = preferences
        if let entry = AppIndex(paths: paths).readApplication(app) { journal.registry.observe(entry) }
        try files.removeItem(at: url(app))
        try StateStore(directory: paths.store).save(journal)
        print("Isolated preview root: " + paths.home)
        return paths
    }

    static func previewEngine(_ paths: Paths, simulateDenial: Bool = false) -> CleanupEngine {
        let log = paths.library("Logs/local.example.browser/演示日志")
        let container = paths.library("Containers/local.example.browser")
        return engine(paths, usage: { Usage(openFiles: [1864: [log]], commandNames: [1864: "示例后台任务"]) },
                      beforeMove: { path in
            if simulateDenial && path == container { throw CocoaError(.fileWriteNoPermission) }
        })
    }
}

extension CleanupEngine {
    func fixtureMove(group: Group, selected: Set<String>, estimates: [String: Estimate], running: [Running],
                     children: [Candidate] = []) throws -> UUID {
        var reviews: [String: DirectoryReview] = [:]
        for candidate in group.candidates + children where selected.contains(candidate.id) && candidate.identity.isDirectory {
            reviews[candidate.id] = DirectoryReview.capture(path: candidate.path, identity: candidate.identity)
        }
        return try move(group: group, selected: selected, estimates: estimates, running: running,
                        children: children, directoryReviews: reviews)
    }

    func fixturePurge(_ id: UUID, selected: Set<String>) throws {
        var reviews: [String: DirectoryReview] = [:]
        let batch = try state.load().batches.first { $0.id == id }
        for item in batch?.items ?? [] where selected.contains(item.id) {
            if let identity = item.trashIdentity, identity.isDirectory, let path = item.destination {
                reviews[item.id] = DirectoryReview.capture(path: path, identity: identity)
            }
        }
        try finalize(id, selected: selected, action: .purge, directoryReviews: reviews)
    }
}

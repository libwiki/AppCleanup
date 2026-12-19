import Darwin
import Foundation

enum LargeFileScope: Sendable {
    case wholeDisk, folders([String])

    func roots(in paths: Paths) -> [String] {
        switch self {
        case .wholeDisk:
            if !paths.inspectHost { return [paths.home] }
            let data = "/System/Volumes/Data"
            return Identity.read(data)?.isDirectory == true ? [data] : ["/"]
        case .folders(let folders):
            return Set(folders).sorted()
        }
    }
}

struct LargeFileSnapshot: Codable, Equatable, Sendable {
    let identity: Identity
    let logicalBytes: Int64
    let allocatedBytes: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int
    let owner: uid_t
    let links: UInt16
    let flags: UInt32

    init(_ info: stat) {
        identity = Identity.from(info)
        logicalBytes = info.st_size
        allocatedBytes = max(0, info.st_blocks) * 512
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
        owner = info.st_uid
        links = info.st_nlink
        flags = info.st_flags
    }

    static func read(_ path: String) -> Self? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & UInt16(S_IFMT) == UInt16(S_IFREG) else { return nil }
        return Self(info)
    }
}

struct LargeFileRow: Identifiable, Sendable {
    let path: String
    let snapshot: LargeFileSnapshot
    var reason: String?
    var id: String { path }
}

struct LargeFileReport: Sendable {
    let rows: [LargeFileRow]
    let unreadable: Int
}

enum LargeFiles {
    static let thresholds = [100, 200, 500, 1_000, 5_000]
    static let defaultMinimumMB = 200
    static let batchGroup = "large-files"

    private static let databaseTypes: Set<String> = [
        "sql", "sqlite", "sqlite2", "sqlite3", "sqlitedb", "db", "db2", "db3", "dbf", "mdb", "accdb",
        "ibd", "myd", "myi", "rdb", "aof", "bson", "duckdb", "realm", "ldb", "sst", "wt", "wal", "dump"
    ]
    private static let diskTypes: Set<String> = [
        "vmdk", "qcow", "qcow2", "vdi", "hdd", "vhd", "vhdx", "avhd", "avhdx", "vmsd", "sparseimage", "sparsebundle", "raw", "img"
    ]
    private static let archiveTypes: Set<String> = ["gz", "zst", "xz", "bz2", "zip", "lz4", "7z", "tgz", "tar"]
    private static let vmFolders: Set<String> = [".colima", ".lima", ".multipass", "com.docker.docker", "virtualbox vms", "parallels"]
    private static let packageTypes: Set<String> = [
        "app", "appex", "bundle", "framework", "plugin", "kext", "pkg", "xpc", "photoslibrary", "photolibrary", "fcpbundle", "backupbundle"
    ]

    static func restriction(_ path: String, snapshot: LargeFileSnapshot,
                            paths: Paths, preferences: CleanupPreferences) -> String? {
        let logical = comparableLocalPath(path)
        let parts = logical.lowercased().split(separator: "/").map(String.init)
        let names = leaf(logical).lowercased().split(separator: ".").map(String.init)
        let extensions = names.dropFirst().reversed().drop(while: { archiveTypes.contains($0) })
        let type = extensions.first ?? ""
        let typeBase = type.split(separator: "-").first.map(String.init) ?? ""
        let name = names.first ?? ""
        if diskTypes.contains(type) || parts.contains(where: { vmFolders.contains($0) || $0.hasSuffix(".pvm")
            || $0.hasSuffix(".vmwarevm") || $0.hasSuffix(".utm") || $0.hasSuffix(".sparsebundle") }) {
            return "虚拟机磁盘或数据 · 仅查看"
        }
        if databaseTypes.contains(type) || databaseTypes.contains(typeBase)
            || name.hasPrefix("ibdata") || name.hasPrefix("ib_logfile") || name.hasPrefix("mysql-bin")
            || parts.contains(where: { ["mysql", "mariadb", "postgresql", "pgsql", "pg_wal", "mongodb", "redis",
                                          "runapp-ready", "#innodb_redo", "#innodb_temp"].contains($0)
                || $0.hasPrefix("postgresql@") || $0.hasPrefix("mysql@") }) {
            return "数据库或备份 · 仅查看"
        }
        if let reason = preferences.reason(for: path, bundles: []) { return reason }
        if parts.contains(where: { let suffix = ($0 as NSString).pathExtension; return packageTypes.contains(suffix) || $0 == ".git" })
            || inside(logical, paths.home + "/Library") {
            return "应用、资料库或版本管理文件 · 仅查看"
        }
        guard (inside(logical, paths.home) || (paths.inspectHost && inside(logical, "/Users/Shared"))),
              snapshot.identity.device == Identity.read(paths.home)?.device,
              snapshot.owner == getuid() else { return "系统、其它用户或其它卷的文件 · 仅查看" }
        if snapshot.flags & UInt32(SF_DATALESS) != 0
            || (try? url(path).resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true {
            return "云端同步文件 · 仅查看"
        }
        guard snapshot.links == 1 else { return "文件有多个硬链接 · 仅查看" }
        return headerRestriction(path, snapshot: snapshot)
    }

    private static func headerRestriction(_ path: String, snapshot: LargeFileSnapshot) -> String? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return "无法核实文件格式 · 仅查看" }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, LargeFileSnapshot(info) == snapshot else {
            return "文件正在变化 · 请重新扫描"
        }
        var header = [UInt8](repeating: 0, count: 16)
        let count = header.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
        guard count >= 0 else { return "无法核实文件格式 · 仅查看" }
        let prefix = header.prefix(count)
        if prefix.starts(with: "SQLite format 3\0".utf8) || prefix.starts(with: "REDIS".utf8)
            || prefix.starts(with: "PGDMP".utf8) {
            return "数据库或备份 · 仅查看"
        }
        if prefix.starts(with: [0x51, 0x46, 0x49, 0xfb]) || prefix.starts(with: "KDMV".utf8)
            || prefix.starts(with: "vhdxfile".utf8) {
            return "虚拟机磁盘或数据 · 仅查看"
        }
        return nil
    }

    static func scan(_ scope: LargeFileScope, paths: Paths, preferences: CleanupPreferences,
                     minimumBytes: Int64 = Int64(thresholds[0]) * 1_000_000, token: ScanToken,
                     progress: (Int) -> Void = { _ in }) -> LargeFileReport {
        var unreadable = 0
        var visited = 0
        var rows: [LargeFileRow] = []
        var discovered = Set<String>()
        var walked: [String] = []
        var lastProgress = ProcessInfo.processInfo.systemUptime
        let mounts = Set(mountPoints() ?? [])
        for requested in scope.roots(in: paths) where !token.cancelled {
            let source = url(requested).standardizedFileURL
            let root = source.resolvingSymlinksInPath().path
            if walked.contains(where: { inside(root, $0) }) { continue }
            guard comparableLocalPath(source.path) == comparableLocalPath(root),
                  let anchor = Identity.read(root), anchor.isDirectory,
                  !isTrash(root), isLocalVolume(root),
                  let entries = files.enumerator(at: url(root), includingPropertiesForKeys: [], options: [],
                                                 errorHandler: { _, _ in unreadable += 1; return !token.cancelled }) else {
                unreadable += 1
                continue
            }
            walked.append(root)
            while !token.cancelled, let entry = entries.nextObject() as? URL {
                let rawPath = entry.path
                visited += 1
                if visited.isMultiple(of: 1_024), ProcessInfo.processInfo.systemUptime - lastProgress >= 0.2 {
                    progress(visited)
                    lastProgress = ProcessInfo.processInfo.systemUptime
                }
                var info = stat()
                guard lstat(rawPath, &info) == 0 else { unreadable += 1; continue }
                let file = Identity.from(info)
                if file.isDirectory {
                    if file.device != anchor.device || mounts.contains(rawPath) || isTrash(rawPath) {
                        entries.skipDescendants()
                    }
                    continue
                }
                guard file.kind == UInt16(S_IFREG), file.device == anchor.device,
                      info.st_blocks >= (minimumBytes + 511) / 512 else { continue }
                // Foundation can enumerate through the data volume or /private/var and return those aliases.
                let path = entry.resolvingSymlinksInPath().path
                let comparable = comparableLocalPath(path)
                guard comparable == comparableLocalPath(rawPath), Identity.read(path) == file,
                      discovered.insert(comparable).inserted else { continue }
                let snapshot = LargeFileSnapshot(info)
                rows.append(LargeFileRow(path: path, snapshot: snapshot,
                                         reason: restriction(path, snapshot: snapshot, paths: paths, preferences: preferences)))
            }
        }
        if !token.cancelled { progress(visited) }
        rows.sort {
            if $0.snapshot.allocatedBytes == $1.snapshot.allocatedBytes { return $0.path < $1.path }
            return $0.snapshot.allocatedBytes > $1.snapshot.allocatedBytes
        }
        return LargeFileReport(rows: rows, unreadable: unreadable)
    }

    private static func isTrash(_ path: String) -> Bool {
        path.split(separator: "/").contains { [".trash", ".trashes"].contains($0.lowercased()) }
    }

    private static func isLocalVolume(_ root: String) -> Bool {
        var volume = statfs()
        return statfs(root, &volume) == 0 && volume.f_flags & UInt32(MNT_LOCAL) != 0
    }
}

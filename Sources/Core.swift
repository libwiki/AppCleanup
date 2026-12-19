import AppKit
import Darwin
import Foundation

let productID = "local.appcleanuptool.desktop"
let files = FileManager.default

struct Paths: Sendable {
    let home: String
    let appRoots: [String]
    let systemRoots: [String]
    let store: String
    let inspectHost: Bool

    static var live: Paths {
        let home = files.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        return Paths(home: home, appRoots: ["/Applications", home + "/Applications"],
                     systemRoots: ["/System/Applications", "/System/Library/CoreServices"],
                     store: home + "/Library/Application Support/AppCleanup", inspectHost: true)
    }

    func library(_ relative: String) -> String { home + "/Library/" + relative }

    func isAppDataContainer(_ path: String) -> Bool {
        let path = comparableLocalPath(path)
        return inside(path, library("Containers")) || inside(path, library("Group Containers"))
    }
}

func inside(_ path: String, _ parent: String) -> Bool {
    path == parent || path.hasPrefix(parent == "/" ? "/" : parent + "/")
}

func comparableLocalPath(_ path: String) -> String {
    let dataVolume = "/System/Volumes/Data"
    let logical = path.hasPrefix(dataVolume + "/") ? String(path.dropFirst(dataVolume.count)) : path
    if ["/private/var", "/private/tmp", "/private/etc"].contains(where: { inside(logical, $0) }) {
        return String(logical.dropFirst("/private".count))
    }
    return logical
}

func leaf(_ path: String) -> String { (path as NSString).lastPathComponent }
func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
func url(_ path: String) -> URL { URL(fileURLWithPath: path) }

func bytes(_ value: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
}

struct Identity: Equatable, Codable, Sendable {
    let device: Int32
    let inode: UInt64
    let born: Int
    let nanos: Int
    let kind: UInt16

    static func read(_ path: String) -> Identity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return from(info)
    }

    static func from(_ info: stat) -> Identity {
        Identity(device: info.st_dev, inode: info.st_ino,
                 born: info.st_birthtimespec.tv_sec, nanos: info.st_birthtimespec.tv_nsec,
                 kind: info.st_mode & UInt16(S_IFMT))
    }

    static func missing(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) != 0 && errno == ENOENT
    }

    var isDirectory: Bool { kind == UInt16(S_IFDIR) }
    var isLink: Bool { kind == UInt16(S_IFLNK) }
}

func canonicalLocation(_ path: String) -> Bool {
    url(path).standardizedFileURL.path == path && url(path).resolvingSymlinksInPath().path == path
}

func mountPoints() -> [String]? {
    var buffer: UnsafeMutablePointer<statfs>?
    let count = getmntinfo(&buffer, MNT_NOWAIT)
    guard count > 0, let buffer else { return nil }
    return (0..<Int(count)).map { index in
        var name = buffer[index].f_mntonname
        return withUnsafeBytes(of: &name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
}

func intersectsMount(_ path: String, mounts: [String]) -> Bool {
    mounts.contains { mount in
        inside(mount, path) || (mount != "/" && mount.hasPrefix("/Volumes/") && inside(path, mount))
    }
}

struct Estimate: Sendable {
    var total: Int64 = 0
    var complete = true
    var readable = true

    var label: String { !readable && total == 0 ? "未知" : (complete ? "" : "≥ ") + bytes(total) }

    mutating func add(_ other: Estimate) {
        total += other.total
        complete = complete && other.complete
        readable = readable && other.readable
    }
}

func estimate(_ path: String, mounts: [String], cancelled: () -> Bool, seconds: Double? = 0.22,
              onFile: ((String, Int64) -> Void)? = nil) -> Estimate {
    guard !cancelled(), let identity = Identity.read(path), !identity.isLink,
          canonicalLocation(path), !intersectsMount(path, mounts: mounts) else {
        return Estimate(complete: false, readable: false)
    }
    var seen = Set<UInt64>()
    var result = Estimate()
    var error = false
    let deadline = seconds.map { ProcessInfo.processInfo.systemUptime + $0 }
    let keys: Set<URLResourceKey> = [.fileAllocatedSizeKey, .totalFileAllocatedSizeKey]
    func count(_ location: URL, file: Identity) {
        guard file.kind == UInt16(S_IFREG), seen.insert(file.inode).inserted else { return }
        do {
            let values = try location.resourceValues(forKeys: keys)
            if let allocated = values.totalFileAllocatedSize ?? values.fileAllocatedSize {
                result.total += Int64(allocated)
                onFile?(location.path, Int64(allocated))
            } else {
                result.complete = false
                result.readable = false
            }
        } catch { result.complete = false; result.readable = false }
    }
    guard identity.isDirectory else { count(url(path), file: identity); return result }
    guard let entries = files.enumerator(at: url(path), includingPropertiesForKeys: Array(keys),
                                         options: [], errorHandler: { _, _ in error = true; return true }) else {
        return Estimate(complete: false, readable: false)
    }
    while !cancelled(), let location = entries.nextObject() as? URL {
        if let deadline, ProcessInfo.processInfo.systemUptime > deadline {
            result.complete = false
            break
        }
        guard let file = Identity.read(location.path) else {
            result.complete = false
            continue
        }
        if file.isLink { continue }
        guard file.device == identity.device else {
            if file.isDirectory { entries.skipDescendants() }
            result.complete = false
            continue
        }
        count(location, file: file)
    }
    if cancelled() || Identity.read(path) != identity { result.complete = false }
    if error { result.complete = false; result.readable = false }
    return result
}

final class ScanToken: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
}

enum Kind: String, Codable, Sendable {
    case app = "应用本体", cache = "缓存", log = "日志", settings = "偏好设置"
    case data = "应用数据", container = "专用容器", system = "开发资源", largeFile = "大文件"
}

struct Candidate: Codable, Identifiable, Sendable {
    let path: String
    let kind: Kind
    let basis: String
    let identity: Identity
    var blocked: String?
    var modifiedAt: Date? = nil
    var root: CandidateRoot? = nil
    var removalIssue: RemovalIssue? = nil
    var id: String { path }
}

struct AppEntry: Codable, Equatable, Sendable {
    let path: String
    let name: String
    let bundle: String
    let version: String
    let protected: Bool
    let identity: Identity
    var executable: String? = nil
    var hasBundledComponents: Bool? = nil
    var bundleIdentifiers: [String]? = nil
}

struct Family: Sendable {
    let name: String
    let bundles: [String]
    let paths: [(String, Kind)]
    let helpers: [String]
    var residueHelper: (path: String, bundle: String)? = nil

    static let all = [
        Family(name: "Postman", bundles: ["com.postmanlabs.mac"], paths: [
            ("Application Support/Postman", .data), ("Caches/com.postmanlabs.mac.ShipIt", .cache)
        ], helpers: ["postman"]),
        Family(name: "Firefox", bundles: ["org.mozilla.firefox", "org.mozilla.nightly", "org.mozilla.nightlyunofficial",
                                         "org.mozilla.firefoxdeveloperedition", "org.mozilla.firefoxbeta",
                                         "org.mozilla.firefoxesr"], paths: [
            ("Application Support/Firefox", .data), ("Caches/Firefox", .cache)
        ], helpers: ["firefox", "firefox nightly", "plugin-container"]),
        Family(name: "DBeaver", bundles: ["org.jkiss.dbeaver.core", "org.jkiss.dbeaver.core.product",
                                          "org.jkiss.dbeaver.ce", "org.jkiss.dbeaver.dbeaver"], paths: [
            ("DBeaverData", .data)
        ], helpers: ["dbeaver"]),
        Family(name: "Microsoft Teams", bundles: ["com.microsoft.teams", "com.microsoft.teams2"], paths: [
            ("Group Containers/UBF8T346G9.com.microsoft.teams", .container),
            ("Application Scripts/UBF8T346G9.com.microsoft.teams", .container),
            ("Application Support/Microsoft/Teams", .data)
        ], helpers: ["microsoft teams", "msteams"]),
        Family(name: "Slack", bundles: ["com.tinyspeck.slackmacgap"], paths: [
            ("Application Support/Slack", .data), ("Caches/com.tinyspeck.slackmacgap.ShipIt", .cache)
        ], helpers: ["slack"]),
        Family(name: "Discord", bundles: ["com.hnc.discord"], paths: [
            ("Application Support/discord", .data), ("Caches/com.hnc.Discord.ShipIt", .cache)
        ], helpers: ["discord"]),
        Family(name: "Cursor", bundles: ["com.todesktop.230313mzl4w4u92"], paths: [
            ("Application Support/Cursor", .data)
        ], helpers: ["cursor"]),
        Family(name: "Figma", bundles: ["com.figma.desktop"], paths: [
            ("Application Support/Figma", .data)
        ], helpers: ["figma"], residueHelper: ("Application Support/Figma/FigmaAgent.app", "com.figma.agent")),
        Family(name: "Google Chrome", bundles: ["com.google.chrome"], paths: [
            ("Application Support/Google/Chrome", .data), ("Caches/Google/Chrome", .cache)
        ], helpers: ["google chrome"]),
        Family(name: "App Cleaner & Uninstaller",
               bundles: ["com.nektony.app-cleaner-siii", "com.nektony.app-cleaner-siii-monitor", "com.nektony.app-cleaner-siii-uihelper"],
               paths: [], helpers: []),
        Family(name: "iTerm", bundles: ["com.googlecode.iterm2"], paths: [
            ("Application Support/iTerm2", .data)
        ], helpers: ["iterm2", "iterm"])
    ]
}

struct Group: Identifiable, Sendable {
    let id: String
    let name: String
    var subtitle: String
    let app: AppEntry?
    let bundles: [String]
    let helpers: [String]
    var candidates: [Candidate]
    var review: String?
    var currentlyRunning = false
    var privacyIdentifiers: [String] = []
    var residueHelper: AppEntry? = nil

    var showURL: URL? { (app?.path ?? candidates.first?.path).map(url) }

    func containsResiduePath(_ path: String) -> Bool {
        guard app == nil, !path.isEmpty else { return false }
        let location = comparableLocalPath(path)
        return candidates.contains { item in
            let directory = comparableLocalPath(item.path)
            return item.identity.isDirectory && location != directory && inside(location, directory)
        }
    }
}

struct SeenApp: Codable, Sendable {
    var locations: [AppEntry]
    var lastName: String? = nil
    var seenInTrash: Bool? = nil
    var trashLocation: AppEntry? = nil
    var verifiedResidue: Bool? = nil
}

struct Registry: Codable, Sendable {
    var apps: [String: SeenApp] = [:]

    mutating func observe(_ app: AppEntry) {
        var seen = apps[app.bundle] ?? SeenApp(locations: [])
        seen.lastName = app.name
        seen.locations.removeAll { $0.path == app.path }
        seen.locations.append(app)
        apps[app.bundle] = seen
    }

    mutating func observeTrash(_ app: AppEntry) {
        var seen = apps[app.bundle] ?? SeenApp(locations: [])
        seen.lastName = app.name
        seen.seenInTrash = true
        seen.trashLocation = app
        apps[app.bundle] = seen
    }
}

struct Running: Sendable {
    let bundle: String
    let path: String
    let executable: String
    var pid: Int? = nil
    var name: String? = nil
    var launchDate: Date? = nil

    init(bundle: String, path: String, executable: String, pid: Int? = nil, name: String? = nil, launchDate: Date? = nil) {
        self.bundle = bundle
        self.path = path
        self.executable = executable
        self.pid = pid
        self.name = name
        self.launchDate = launchDate
    }

    init(_ application: NSRunningApplication) {
        let pid = application.processIdentifier
        self.init(bundle: application.bundleIdentifier?.lowercased() ?? "",
                  path: application.bundleURL?.resolvingSymlinksInPath().path ?? "",
                  executable: application.executableURL?.resolvingSymlinksInPath().path ?? "",
                  pid: Int(pid), name: application.localizedName,
                  launchDate: application.launchDate ?? Self.userProcessLaunchDate(pid))
    }

    private static func userProcessLaunchDate(_ pid: pid_t) -> Date? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_uid == getuid(), info.pbi_ruid == getuid(),
              info.pbi_start_tvsec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }

    var label: String {
        let executableName = name ?? (executable.isEmpty ? nil : leaf(executable))
        guard let pid else { return executableName ?? bundle }
        return (executableName ?? bundle) + "（PID \(pid)）"
    }
}

func runningApps() -> [Running] {
    NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }.map(Running.init)
}

enum Section: String, CaseIterable, Sendable {
    case apps = "已安装应用", remnants = "卸载残留", largeFiles = "大文件", developer = "开发资源"
    case components = "启动项与组件", preferences = "扫描与保护"

    var readOnly: Bool { self == .developer || self == .components }

    var icon: String {
        switch self {
        case .apps: "shippingbox"
        case .remnants: "trash"
        case .largeFiles: "doc.text.magnifyingglass"
        case .developer: "chevron.left.forwardslash.chevron.right"
        case .components: "bolt.horizontal.circle"
        case .preferences: "lock.shield"
        }
    }
}

struct Inventory: Sendable {
    var apps: [Group]
    var remnants: [Group]
    var developer: [Group]
    var registry: Registry
    var incomplete: [String]
    var components: [Group] = []
}

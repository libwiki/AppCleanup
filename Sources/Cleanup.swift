import AppKit
import Darwin
import Foundation

struct CleanupError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

enum RemovalIssue: String, Codable, LocalizedError, Sendable {
    case authorization, readOnly

    var errorDescription: String? {
        switch self {
        case .authorization: "macOS 未允许移动此项目。"
        case .readOnly: "该位置为只读，无法移入废纸篓。"
        }
    }

    static func check(_ path: String) -> Self? {
        if faccessat(AT_FDCWD, path, _DELETE_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0 { return nil }
        return from(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
    }

    static func from(_ error: Error) -> Self? {
        if let issue = error as? Self { return issue }
        var current = error as NSError
        for _ in 0..<6 {
            if current.domain == NSPOSIXErrorDomain {
                switch Int32(current.code) {
                case EPERM, EACCES: return .authorization
                case EROFS: return .readOnly
                default: break
                }
            }
            if current.domain == NSCocoaErrorDomain {
                switch current.code {
                case CocoaError.fileReadNoPermission.rawValue, CocoaError.fileWriteNoPermission.rawValue: return .authorization
                case CocoaError.fileWriteVolumeReadOnly.rawValue: return .readOnly
                default: break
                }
            }
            guard let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            current = underlying
        }
        return nil
    }
}

enum Step: String, Codable, Sendable {
    case pending = "待处理", moving = "移动中", trashed = "已移入废纸篓"
    case deleting = "删除中", deleted = "已永久删除", restoring = "恢复中", restored = "已恢复"
    case skipped = "已跳过", failed = "失败", review = "待核对"
}

struct Change: Codable, Identifiable, Sendable {
    let candidate: Candidate
    let estimatedBytes: Int64?
    var status: Step = .pending
    var detail = ""
    var destination: String?
    var trashIdentity: Identity?
    var directoryReview: DirectoryReview?
    var largeFile: LargeFileSnapshot?
    var removalIssue: RemovalIssue?
    var id: String { candidate.path }
}

struct Batch: Codable, Identifiable, Sendable {
    var id = UUID()
    var date = Date()
    let groupID: String
    let name: String
    let appPath: String?
    let bundles: [String]
    let helpers: [String]
    var items: [Change]
    var availableBefore: Int64?
    var availableAfter: Int64?
    var privacyIdentifiers: [String]?
    var privacyFailures: [String]?
}

struct Journal: Codable, Sendable {
    var registry = Registry()
    var batches: [Batch] = []
    var settings: CleanupPreferences?
    var deniedRemovals: [String: Identity]?
    var preferences: CleanupPreferences { settings ?? CleanupPreferences() }

    func removalIssue(for candidate: Candidate) -> RemovalIssue? {
        Self.removalIssue(for: candidate, denied: deniedRemovals)
    }

    static func removalIssue(for candidate: Candidate, denied: [String: Identity]?) -> RemovalIssue? {
        if denied?[candidate.path] == candidate.identity { return .authorization }
        return RemovalIssue.check(candidate.path)
    }

    func checkingRemovalAccess(_ candidate: Candidate) -> Candidate {
        var item = candidate
        if let issue = removalIssue(for: candidate) {
            item.removalIssue = issue
            item.blocked = issue.errorDescription
        }
        return item
    }

    mutating func noteRemovalDenial(for candidate: Candidate) {
        var denied = deniedRemovals ?? [:]
        denied[candidate.path] = candidate.identity
        deniedRemovals = denied
    }

    mutating func clearRemovalDenials(_ selected: Set<String>) {
        for path in selected { deniedRemovals?.removeValue(forKey: path) }
    }
}

struct StateStore: Sendable {
    let directory: String
    var statePath: String { directory + "/State.json" }

    func load() throws -> Journal {
        if Identity.missing(statePath) { return Journal() }
        guard canonicalLocation(statePath), canonicalLocation(directory) else {
            throw CleanupError("清理记录路径无法验证")
        }
        return try JSONDecoder().decode(Journal.self, from: Data(contentsOf: url(statePath)))
    }

    func save(_ journal: Journal) throws {
        guard canonicalLocation(directory), canonicalLocation(statePath) else {
            throw CleanupError("清理记录路径无法验证")
        }
        try files.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(journal).write(to: url(statePath), options: .atomic)
    }

    func exclusive<T>(_ work: () throws -> T) throws -> T {
        guard canonicalLocation(directory) else { throw CleanupError("清理记录路径无法验证") }
        try files.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let descriptor = open(directory + "/.lock", O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CleanupError("无法锁定清理记录") }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw CleanupError("另一个窗口正在更新清理记录") }
        return try work()
    }
}

private func command(_ executable: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = url(executable)
    process.arguments = arguments
    process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    pipe.fileHandleForWriting.closeFile()
    let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12, execute: deadline)
    defer { deadline.cancel() }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0, let output = String(data: data, encoding: .utf8) else {
        throw CleanupError("无法完成系统占用检查（" + leaf(executable) + "）")
    }
    return output
}

struct Usage: Sendable {
    var openFiles: [Int: [String]] = [:]
    var programs: [Int: String] = [:]
    var services: [Int: [String]] = [:]
    var commandNames: [Int: String] = [:]

    static func live() throws -> Usage {
        let openFiles = try command("/usr/sbin/lsof", ["-nP", "-w", "-F0pcn"])
        let programs = try command("/bin/ps", ["-axo", "pid=,comm="])
        let services = try command("/bin/launchctl", ["list"])
        let usage = parse(openFiles: openFiles, programs: programs, services: services)
        guard !usage.programs.isEmpty, !usage.openFiles.isEmpty else {
            throw CleanupError("无法读取进程或文件占用")
        }
        return usage
    }

    static func parse(openFiles: String, programs: String, services: String) -> Usage {
        var result = Usage()
        var process: Int?
        for field in openFiles.split(separator: "\0") {
            let value = field.drop(while: { $0 == "\n" })
            if value.hasPrefix("p") {
                process = Int(value.dropFirst())
            } else if let process, value.hasPrefix("c") {
                result.commandNames[process] = String(value.dropFirst())
            } else if let process, value.hasPrefix("n/") {
                result.openFiles[process, default: []].append(comparableLocalPath(String(value.dropFirst())))
            }
        }
        for line in programs.split(separator: "\n") {
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int(fields[0]) else { continue }
            result.programs[pid] = String(fields[1])
        }
        for line in services.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, let pid = Int(fields[0]) else { continue }
            result.services[pid, default: []].append(String(fields[2]))
        }
        return result
    }

    private func associatedPIDs(labels: [String], helpers names: [String], installationPaths: [String]) -> Set<Int> {
        let servicePIDs = services.compactMap { pid, services -> Int? in
            let matches = services.contains { value in
                let service = value.lowercased()
                return labels.contains { service == $0 || service.hasPrefix($0 + ".")
                    || service.hasPrefix("application." + $0 + ".") || service.contains("." + $0 + ".") }
            }
            return matches ? pid : nil
        }
        let installationPaths = installationPaths.map(comparableLocalPath)
        let genericExecutables = ["electron", "java", "python", "python3", "node", "sh", "bash", "zsh"]
        let helpers = names.map { $0.lowercased() }.filter { !genericExecutables.contains($0) }
        let appPIDs = programs.compactMap { pid, executable -> Int? in
            let name = leaf(executable).lowercased()
            let programPath = comparableLocalPath(executable)
            let matches = installationPaths.contains { inside(programPath, $0) }
                || labels.contains { name == $0 || name.hasPrefix($0 + ".") }
                || helpers.contains { name == $0 || name.hasPrefix($0 + " helper") }
            return matches ? pid : nil
        }
        return Set(servicePIDs + appPIDs)
    }

    private func occupationReason(_ pids: Set<Int>) -> String? {
        guard !pids.isEmpty else { return nil }
        let names = pids.sorted().map { pid in
            let name = programs[pid].map(leaf) ?? commandNames[pid] ?? services[pid]?.first
            return name.map { "\($0)（PID \(pid)）" } ?? "PID \(pid)"
        }
        return "应用、后台服务或文件仍在使用 · " + names.joined(separator: "、")
    }

    func reason(_ batch: Batch, path: String, historicalPaths: [String]) -> String? {
        let installationPaths = historicalPaths + (batch.appPath.map { [$0] } ?? [])
        let associated = associatedPIDs(labels: batch.bundles, helpers: batch.helpers, installationPaths: installationPaths)
        let target = comparableLocalPath(path)
        let filePIDs = openFiles.compactMap { pid, paths in paths.contains { inside($0, target) } ? pid : nil }
        let programPIDs = programs.compactMap { pid, executable in
            executable.hasPrefix("/") && inside(comparableLocalPath(executable), target) ? pid : nil
        }
        return occupationReason(associated.union(filePIDs).union(programPIDs))
    }

    func reviewingResidues(_ groups: [Group], registry: Registry) -> [Group] {
        let roots = Set(groups.flatMap { $0.candidates.map { comparableLocalPath($0.path) } })
        var occupants: [String: Set<Int>] = [:]
        func record(_ location: String, pid: Int) {
            guard location.hasPrefix("/") else { return }
            var cursor = comparableLocalPath(location)
            while cursor != "/" {
                if roots.contains(cursor) { occupants[cursor, default: []].insert(pid) }
                let above = parent(cursor)
                guard !above.isEmpty, above != cursor else { break }
                cursor = above
            }
        }
        for (pid, paths) in openFiles {
            for path in paths { record(path, pid: pid) }
        }
        for (pid, executable) in programs { record(executable, pid: pid) }
        return groups.map { group in
            var updated = group
            let history = group.bundles.flatMap { registry.apps[$0]?.locations.map(\.path) ?? [] }
            let associated = associatedPIDs(labels: group.bundles, helpers: group.helpers, installationPaths: history)
            var all = associated
            for index in updated.candidates.indices {
                let path = comparableLocalPath(updated.candidates[index].path)
                let pids = associated.union(occupants[path] ?? [])
                all.formUnion(pids)
                if let reason = occupationReason(pids) { updated.candidates[index].blocked = reason }
            }
            if let reason = occupationReason(all) {
                updated.currentlyRunning = true
                updated.review = reason
                updated.subtitle = updated.subtitle.replacingOccurrences(of: "可清理", with: "有项目正在使用")
            }
            return updated
        }
    }

    func largeFileOccupations(_ paths: Set<String>) -> [String: String] {
        var occupied: [String: Set<Int>] = [:]
        for (pid, entries) in openFiles {
            for entry in entries {
                let path = comparableLocalPath(entry)
                if paths.contains(path) { occupied[path, default: []].insert(pid) }
            }
        }
        for (pid, program) in programs {
            let path = comparableLocalPath(program)
            if paths.contains(path) { occupied[path, default: []].insert(pid) }
        }
        return occupied.mapValues { pids in
            let names = pids.sorted().map { pid in
                let name = programs[pid].map(leaf) ?? commandNames[pid]
                return name.map { "\($0)（PID \(pid)）" } ?? "PID \(pid)"
            }
            return "正在使用 · " + names.joined(separator: "、")
        }
    }

}

enum FinalAction: String, Sendable { case purge = "永久删除", restore = "恢复所选" }

struct CleanupEngine: Sendable {
    let paths: Paths
    let state: StateStore
    let inspectUsage: @Sendable () throws -> Usage
    let monotonicTime: @Sendable () -> TimeInterval
    let trash: @Sendable (String) throws -> String?
    let resetPrivacy: (@Sendable (String) throws -> Void)?

    init(paths: Paths, inspectUsage: @escaping @Sendable () throws -> Usage = { try Usage.live() },
         monotonicTime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         trash: @escaping @Sendable (String) throws -> String? = { path in
        var result: NSURL?
        try files.trashItem(at: url(path), resultingItemURL: &result)
        return (result as URL?)?.standardizedFileURL.path
    }, resetPrivacy: (@Sendable (String) throws -> Void)? = nil) {
        self.paths = paths
        self.state = StateStore(directory: paths.store)
        self.inspectUsage = inspectUsage
        self.monotonicTime = monotonicTime
        self.trash = trash
        if let resetPrivacy {
            self.resetPrivacy = resetPrivacy
        } else if paths.inspectHost {
            self.resetPrivacy = { id in _ = try command("/usr/bin/tccutil", ["reset", "All", id]) }
        } else {
            self.resetPrivacy = nil
        }
    }

    private func batchUsage(refreshing: Bool) -> () throws -> Usage {
        var snapshot: Result<Usage, Error>?
        var measuredAt: TimeInterval = 0
        return {
            if let snapshot, !refreshing || monotonicTime() - measuredAt < 2 {
                return try snapshot.get()
            }
            let updated = Result { try inspectUsage() }
            snapshot = updated
            measuredAt = monotonicTime()
            return try updated.get()
        }
    }

    func reconcile() throws -> Journal {
        try state.exclusive {
            var journal = try state.load()
            var changed = false
            for batch in journal.batches.indices {
                for row in journal.batches[batch].items.indices {
                    var item = journal.batches[batch].items[row]
                    switch item.status {
                    case .moving:
                        if Identity.read(item.candidate.path) == item.candidate.identity {
                            item.status = .pending
                        } else {
                            item.status = .review
                            item.detail = "移动时中断，无法核实废纸篓位置"
                        }
                    case .deleting, .restoring:
                        if trashItemMatches(item) {
                            item.status = .trashed
                        } else if item.status == .restoring, let identity = item.trashIdentity,
                                  Identity.read(item.candidate.path) == identity,
                                  let destination = item.destination, Identity.missing(destination) {
                            item.status = .restored
                        } else {
                            item.status = .review
                            item.detail = "上次操作结果无法核实"
                        }
                    case .trashed:
                        guard !trashItemMatches(item) else { continue }
                        item.status = .review
                        item.detail = "废纸篓条目已变化或已由访达移除"
                    default: continue
                    }
                    changed = true
                    journal.batches[batch].items[row] = item
                }
            }
            if changed { try state.save(journal) }
            return journal
        }
    }

    func updatePreferences(_ change: PreferenceChange) throws -> Journal {
        try state.exclusive {
            var journal = try state.load()
            var settings = journal.preferences
            switch change {
            case .protectApp(let bundle): settings.protectedBundles.insert(bundle)
            case .unprotectApp(let bundle): settings.protectedBundles.remove(bundle)
            case .protectPath(let path):
                guard canonicalLocation(path), Identity.read(path) != nil else { throw CleanupError("无法验证要保护的路径") }
                settings.protectedPaths.insert(path)
            case .unprotectPath(let path): settings.protectedPaths.remove(path)
            case .removeLocation(let path): settings.scanLocations.removeAll { $0.path == path }
            case .addLocations(let pathsToAdd):
                for path in pathsToAdd {
                    if !observeTrashApp(path, registry: &journal.registry) {
                        let location = try ScanLocation(path, paths: paths)
                        if !settings.scanLocations.contains(location) { settings.scanLocations.append(location) }
                    }
                }
            case .inspectTrash:
                let directory = paths.home + "/.Trash"
                guard canonicalLocation(directory) else { throw CleanupError("废纸篓路径无法核实") }
                for name in try files.contentsOfDirectory(atPath: directory) where name.lowercased().hasSuffix(".app") {
                    _ = observeTrashApp(directory + "/" + name, registry: &journal.registry)
                }
            case .addProjects(let projectPaths):
                var registered = settings.projects
                for path in projectPaths {
                    try validateProjectDirectory(path, home: paths.home)
                    if !registered.contains(path) { registered.append(path) }
                }
                settings.projectDirectories = registered
            case .removeProject(let path):
                settings.projectDirectories = settings.projects.filter { $0 != path }
            }
            journal.settings = settings
            try state.save(journal)
            return journal
        }
    }

    private func observeTrashApp(_ path: String, registry: inout Registry) -> Bool {
        guard parent(path) == paths.home + "/.Trash", let app = AppIndex(paths: paths).readApplication(path) else { return false }
        registry.observeTrash(app)
        return true
    }

    func saveObservations(_ registry: Registry) throws {
        try state.exclusive {
            var current = try state.load()
            for (id, item) in registry.apps {
                if item.verifiedResidue == true {
                    var seen = current.registry.apps[id] ?? SeenApp(locations: [])
                    seen.verifiedResidue = true
                    current.registry.apps[id] = seen
                }
                if let trash = item.trashLocation, Identity.read(trash.path) == trash.identity {
                    current.registry.observeTrash(trash)
                }
                for location in item.locations {
                    if Identity.read(location.path) == location.identity { current.registry.observe(location) }
                }
            }
            try state.save(current)
        }
    }

    func move(group: Group, selected: Set<String>, estimates: [String: Estimate], running: [Running],
              children: [Candidate] = [], directoryReviews: [String: DirectoryReview],
              resetAppPermissions: Bool = false) throws -> UUID {
        try state.exclusive {
            var journal = try state.load()
            let items = (group.candidates + children).filter { selected.contains($0.id) && $0.blocked == nil }
            guard !items.isEmpty else { throw CleanupError("没有可清理的项目") }
            let ids = Set(items.map(\.id))
            for item in items {
                var directory = parent(item.path)
                while directory != "/" && !directory.isEmpty {
                    guard !ids.contains(directory) else { throw CleanupError("请在整个目录和子项目之间选择一项") }
                    directory = parent(directory)
                }
            }
            let batch = Batch(groupID: group.id, name: group.name, appPath: group.app?.path,
                              bundles: group.bundles, helpers: group.helpers,
                              items: items.map { Change(candidate: $0, estimatedBytes: estimates[$0.id]?.total,
                                                       directoryReview: directoryReviews[$0.id]) },
                              privacyIdentifiers: resetAppPermissions ? group.privacyIdentifiers : nil)
            journal.batches.insert(batch, at: 0)
            try state.save(journal)
            try executeMoves(&journal, index: 0, running: running)
            return batch.id
        }
    }

    func quickUninstall(_ original: Group, running: [Running], estimates: [String: Estimate]) throws -> UUID {
        let journal = try state.load()
        let inventory = scanInventory(paths: paths, registry: journal.registry, running: running, token: ScanToken(),
                                      onlyBundles: Set(original.bundles), preferences: journal.preferences)
        let groups = original.app == nil ? inventory.remnants : inventory.apps
        guard let group = groups.first(where: { $0.id == original.id && Set($0.bundles) == Set(original.bundles) }),
              group.app?.identity == original.app?.identity else {
            throw CleanupError("应用或残留状态已变化，请刷新后核对")
        }
        let eligible = group.candidates.filter {
            $0.blocked == nil && journal.preferences.reason(for: $0.path, bundles: group.bundles) == nil
        }
        let selected = eligible.filter { item in
            !eligible.contains { other in item.path != other.path && inside(item.path, other.path) }
        }
        if let app = group.app, !selected.contains(where: { $0.kind == .app && $0.path == app.path }) {
            let reason = journal.preferences.reason(for: app.path, bundles: group.bundles)
                ?? group.candidates.first { $0.kind == .app }?.blocked
            throw CleanupError(reason ?? "应用本体无法安全移除，关联文件已保留")
        }
        guard !selected.isEmpty else { throw CleanupError(group.review ?? "没有可清理的项目") }
        var reviews: [String: DirectoryReview] = [:]
        for item in selected where item.identity.isDirectory {
            reviews[item.id] = DirectoryReview.capture(path: item.path, identity: item.identity)
        }
        return try move(group: group, selected: Set(selected.map(\.id)), estimates: estimates, running: running,
                        directoryReviews: reviews, resetAppPermissions: !group.privacyIdentifiers.isEmpty)
    }

    func moveLargeFiles(_ selected: [LargeFileRow]) throws -> UUID {
        try state.exclusive {
            var journal = try state.load()
            var seen = Set<String>()
            let changes = selected.filter { $0.reason == nil && seen.insert(comparableLocalPath($0.path)).inserted }.map { row in
                let candidate = Candidate(path: row.path, kind: .largeFile, basis: "来自大文件扫描",
                                          identity: row.snapshot.identity, blocked: nil)
                return Change(candidate: candidate, estimatedBytes: row.snapshot.allocatedBytes, largeFile: row.snapshot)
            }
            guard !changes.isEmpty else { throw CleanupError("没有勾选可清理的大文件") }
            let batch = Batch(groupID: LargeFiles.batchGroup, name: "大文件清理", appPath: nil,
                              bundles: [], helpers: [], items: changes)
            journal.batches.insert(batch, at: 0)
            try state.save(journal)
            try executeMoves(&journal, index: 0, running: [])
            return batch.id
        }
    }

    func resume(_ id: UUID, running: [Running]) throws {
        try state.exclusive {
            var journal = try state.load()
            guard let index = journal.batches.firstIndex(where: { $0.id == id }) else { throw CleanupError("未找到该批次") }
            try executeMoves(&journal, index: index, running: running)
        }
    }

    func batchResult(_ id: UUID) throws -> Batch {
        guard let batch = try state.load().batches.first(where: { $0.id == id }) else {
            throw CleanupError("无法读取本次清理结果")
        }
        return batch
    }

    func discardResult(_ id: UUID) throws {
        try state.exclusive {
            var journal = try state.load()
            guard let index = journal.batches.firstIndex(where: { $0.id == id }) else { return }
            journal.batches.remove(at: index)
            try state.save(journal)
        }
    }

    func clearRemovalDenials(_ selected: Set<String>) throws {
        try state.exclusive {
            var journal = try state.load()
            journal.clearRemovalDenials(selected)
            try state.save(journal)
        }
    }

    func recheckSkipped(_ id: UUID, running: [Running], afterAuthorization: Bool = false) throws -> (journal: Journal, ready: Set<String>) {
        try state.exclusive {
            var journal = try state.load()
            guard let index = journal.batches.firstIndex(where: { $0.id == id }) else { throw CleanupError("未找到该批次") }
            let batch = journal.batches[index]
            let skipped = batch.items.indices.filter { batch.items[$0].status == .skipped }
            guard !skipped.isEmpty else { return (journal, []) }
            if afterAuthorization {
                journal.clearRemovalDenials(Set(skipped.compactMap { position in
                    let item = batch.items[position]
                    return item.removalIssue == .authorization ? item.id : nil
                }))
            }
            let preferences = journal.preferences
            let (fresh, registry) = currentGroup(batch, journal: journal, running: running)
            let historical = historicalPaths(batch, registry: registry)
            let usage = batchUsage(refreshing: false)
            var appNeedsMove = needsAppMove(batch)
            var ready = Set<String>()
            for position in skipped {
                let item = batch.items[position]
                do {
                    try validateMove(item, in: batch, fresh: fresh, appNeedsMove: appNeedsMove, historical: historical,
                                     preferences: preferences, denied: journal.deniedRemovals, usage: usage)
                    ready.insert(item.id)
                    if item.candidate.kind == .app { appNeedsMove = false }
                    journal.batches[index].items[position].detail = ""
                    journal.batches[index].items[position].removalIssue = nil
                } catch {
                    let issue = RemovalIssue.from(error)
                    journal.batches[index].items[position].removalIssue = issue
                    if issue == .authorization { journal.noteRemovalDenial(for: item.candidate) }
                    journal.batches[index].items[position].detail = issue?.errorDescription ?? error.localizedDescription
                }
            }
            try state.save(journal)
            return (journal, ready)
        }
    }

    func retrySkipped(_ id: UUID, selected: Set<String>, running: [Running]) throws {
        try state.exclusive {
            var journal = try state.load()
            guard let index = journal.batches.firstIndex(where: { $0.id == id }) else { throw CleanupError("未找到该批次") }
            try executeMoves(&journal, index: index, running: running, retrying: selected)
        }
    }

    private func currentGroup(_ batch: Batch, journal: Journal, running: [Running]) -> (Group?, Registry) {
        if batch.groupID == LargeFiles.batchGroup { return (nil, journal.registry) }
        let inventory = scanInventory(paths: paths, registry: journal.registry, running: running, token: ScanToken(),
                                      onlyBundles: Set(batch.bundles), preferences: journal.preferences)
        let appMoved = batch.items.contains { $0.candidate.kind == .app && [.trashed, .deleted].contains($0.status) }
        let group = inventory.apps.first { $0.id == batch.groupID }
            ?? inventory.remnants.first {
                $0.id == batch.groupID || (appMoved && !Set($0.bundles).isDisjoint(with: batch.bundles))
            }
        return (group, inventory.registry)
    }

    private func historicalPaths(_ batch: Batch, registry: Registry) -> [String] {
        batch.bundles.flatMap { registry.apps[$0]?.locations.map(\.path) ?? [] }
    }

    private func needsAppMove(_ batch: Batch) -> Bool {
        batch.items.contains { $0.candidate.kind == .app && ![.trashed, .deleted].contains($0.status) }
    }

    private func validateMove(_ item: Change, in batch: Batch, fresh: Group?, appNeedsMove: Bool,
                              historical: [String], preferences: CleanupPreferences, denied: [String: Identity]?,
                              usage: () throws -> Usage) throws {
        let target = item.candidate
        if batch.groupID == LargeFiles.batchGroup {
            guard let snapshot = item.largeFile, snapshot.identity == target.identity,
                  target.stillMatches(), LargeFileSnapshot.read(target.path) == snapshot else {
                throw CleanupError("文件身份或内容已变化，请重新扫描")
            }
            if let reason = LargeFiles.restriction(target.path, snapshot: snapshot, paths: paths, preferences: preferences) {
                throw CleanupError(reason)
            }
            if let issue = Journal.removalIssue(for: target, denied: denied) { throw issue }
            try checkUnused(batch, path: target.path, usage: usage(), historical: [])
            return
        }
        if let reason = preferences.reason(for: target.path, bundles: batch.bundles) { throw CleanupError(reason) }
        let anchorPath = target.root?.path ?? target.path
        let anchorIdentity = target.root?.identity ?? target.identity
        guard let candidate = fresh?.candidates.first(where: { $0.id == anchorPath }),
              candidate.identity == anchorIdentity, candidate.kind == target.kind,
              target.stillMatches(), target.identity.device == Identity.read(paths.home)?.device else {
            throw CleanupError("路径或文件归属已变化，请重新扫描")
        }
        if let reason = candidate.blocked { throw CleanupError(reason) }
        if target.root != nil && !candidate.canExpand { throw CleanupError("原目录无法验证，子项目已保留") }
        try checkUnused(batch, path: target.path, usage: usage(), historical: historical)
        if appNeedsMove && item.candidate.kind != .app {
            throw CleanupError("应用本体尚未移除，关联数据已保留")
        }
        if let issue = Journal.removalIssue(for: target, denied: denied) { throw issue }
        if target.identity.isDirectory {
            _ = try DirectoryReview.verify(item.directoryReview, path: target.path, identity: target.identity)
            try checkUnused(batch, path: target.path, usage: usage(), historical: historical)
        }
        guard target.stillMatches() else {
            throw CleanupError("文件在确认后已变化")
        }
    }

    private func executeMoves(_ journal: inout Journal, index: Int, running: [Running], retrying: Set<String>? = nil) throws {
        let batch = journal.batches[index]
        let positions = batch.items.indices.filter { position in
            let item = batch.items[position]
            if let retrying { return item.status == .skipped && retrying.contains(item.id) }
            return item.status == .pending
        }
        guard !positions.isEmpty else { return }
        let preferences = journal.preferences
        let (fresh, registry) = currentGroup(batch, journal: journal, running: running)
        journal.registry = registry
        let historical = historicalPaths(batch, registry: registry)
        let usage = batchUsage(refreshing: true)
        var appNeedsMove = needsAppMove(batch)
        for position in positions {
            var item = batch.items[position]
            do {
                try validateMove(item, in: batch, fresh: fresh, appNeedsMove: appNeedsMove,
                                 historical: historical, preferences: preferences, denied: journal.deniedRemovals, usage: usage)
            } catch {
                item.status = .skipped
                item.removalIssue = RemovalIssue.from(error)
                if item.removalIssue == .authorization { journal.noteRemovalDenial(for: item.candidate) }
                item.detail = item.removalIssue?.errorDescription ?? error.localizedDescription
                journal.batches[index].items[position] = item
                try state.save(journal)
                continue
            }

            item.status = .moving
            journal.batches[index].items[position] = item
            try state.save(journal)
            do {
                guard item.candidate.stillMatches(),
                      item.largeFile.map({ LargeFileSnapshot.read(item.id) == $0 }) ?? true else {
                    throw CleanupError("文件在确认后已变化")
                }
                let destination = try trash(item.candidate.path)
                item.destination = destination
                item.trashIdentity = destination.flatMap { Identity.read($0) }
                if Identity.missing(item.candidate.path) && trashItemMatches(item) {
                    item.status = .trashed
                    item.detail = ""
                    item.removalIssue = nil
                } else {
                    item.status = .review
                    item.detail = "无法核实移动结果，请在访达中检查"
                }
            } catch {
                let sourceIntact = Identity.read(item.candidate.path) == item.candidate.identity
                item.removalIssue = sourceIntact ? RemovalIssue.from(error) : nil
                if item.removalIssue == .authorization { journal.noteRemovalDenial(for: item.candidate) }
                item.status = !sourceIntact ? .review : item.removalIssue != nil ? .skipped : .failed
                item.detail = item.removalIssue?.errorDescription ?? error.localizedDescription
            }
            if item.candidate.kind == .app && item.status == .trashed { appNeedsMove = false }
            journal.batches[index].items[position] = item
            try state.save(journal)
        }
        try resetUninstalledAppPrivacy(&journal, index: index)
    }

    private func resetUninstalledAppPrivacy(_ journal: inout Journal, index: Int) throws {
        let batch = journal.batches[index]
        guard let resetPrivacy, let identifiers = batch.privacyIdentifiers, !identifiers.isEmpty,
              batch.privacyFailures == nil else { return }
        if let appPath = batch.appPath {
            guard Identity.missing(appPath),
                  batch.items.contains(where: { $0.candidate.kind == .app && $0.status == .trashed }) else { return }
        } else {
            guard batch.items.allSatisfy({ $0.status == .trashed }) else { return }
        }
        var indexer = AppIndex(paths: paths)
        let installed = indexer.apps(locations: journal.preferences.scanLocations)
        let installedIDs = Set(installed.flatMap { ($0.bundleIdentifiers ?? [$0.bundle]).map { $0.lowercased() } })
        let runningIDs = Set(runningApps().map(\.bundle))
        var failures: [String] = []
        for id in Set(identifiers).sorted() {
            let key = id.lowercased()
            guard validBundleID(key), !key.hasPrefix("com.apple."), key != productID,
                  indexer.incomplete.isEmpty, !installedIDs.contains(key), !runningIDs.contains(key),
                  indexer.linkedCopies([key], known: installed).isEmpty else {
                failures.append(id)
                continue
            }
            do { try resetPrivacy(id) }
            catch { failures.append(id) }
        }
        journal.batches[index].privacyFailures = failures
        try state.save(journal)
    }

    private func checkUnused(_ batch: Batch, path: String, usage: Usage, historical: [String]) throws {
        guard let mounts = mountPoints(), !intersectsMount(path, mounts: mounts) else {
            throw CleanupError("路径与挂载点关联或挂载状态无法核实")
        }
        if let reason = usage.reason(batch, path: path, historicalPaths: historical) { throw CleanupError(reason) }
    }

    private func trashItemMatches(_ item: Change) -> Bool {
        guard let path = item.destination, let identity = item.trashIdentity,
              comparableLocalPath(parent(path)) == paths.home + "/.Trash", canonicalLocation(path),
              !identity.isLink else { return false }
        return Identity.read(path) == identity
    }

    func finalize(_ id: UUID, selected: Set<String>, action: FinalAction,
                  directoryReviews: [String: DirectoryReview] = [:]) throws {
        try state.exclusive {
            var journal = try state.load()
            guard let index = journal.batches.firstIndex(where: { $0.id == id }) else { throw CleanupError("未找到该批次") }
            let batch = journal.batches[index]
            let historical = historicalPaths(batch, registry: journal.registry)
            let preferences = journal.preferences
            let usage = batchUsage(refreshing: true)
            let trashPath = paths.home + "/.Trash"
            if action == .purge {
                journal.batches[index].availableBefore = capacity(trashPath)
                journal.batches[index].availableAfter = nil
            }
            for position in batch.items.indices where selected.contains(batch.items[position].id) {
                var item = batch.items[position]
                guard item.status == .trashed, let destination = item.destination else { continue }
                guard trashItemMatches(item) else {
                    item.status = .review; item.detail = "废纸篓条目已移动、替换或无法核实"
                    journal.batches[index].items[position] = item
                    try state.save(journal)
                    continue
                }
                do {
                    if action == .purge, let reason = preferences.reason(for: item.id, bundles: batch.bundles) {
                        throw CleanupError(reason)
                    }
                    try checkUnused(batch, path: destination, usage: usage(), historical: historical)
                    if action == .purge, let identity = item.trashIdentity, identity.isDirectory {
                        let current = try DirectoryReview.verify(directoryReviews[item.id], path: destination, identity: identity)
                        if let original = item.directoryReview?.fingerprint, current != original {
                            throw CleanupError("废纸篓里的目录内容已变化。已保留，请在访达核对或恢复后重新预览")
                        }
                        try checkUnused(batch, path: destination, usage: usage(), historical: historical)
                    }
                    if action == .restore {
                        let original = item.candidate.path
                        guard let mounts = mountPoints(), !intersectsMount(original, mounts: mounts),
                              Identity.missing(original), canonicalLocation(parent(original)),
                              let directory = Identity.read(parent(original)), directory.isDirectory,
                              directory.device == item.candidate.identity.device else {
                            throw CleanupError("原路径已被占用或无法访问，两份文件已保留")
                        }
                    }
                } catch {
                    item.detail = error.localizedDescription
                    journal.batches[index].items[position] = item
                    try state.save(journal)
                    continue
                }
                item.status = action == .purge ? .deleting : .restoring
                journal.batches[index].items[position] = item
                try state.save(journal)
                do {
                    guard trashItemMatches(item) else { throw CleanupError("废纸篓条目在确认后发生变化") }
                    if action == .purge {
                        try files.removeItem(at: url(destination))
                        item.status = .deleted
                    } else {
                        guard renamex_np(destination, item.candidate.path, UInt32(RENAME_EXCL)) == 0 else {
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        item.status = .restored
                    }
                    item.detail = ""
                } catch {
                    item.status = trashItemMatches(item) ? .trashed : .review
                    item.detail = error.localizedDescription
                }
                journal.batches[index].items[position] = item
                try state.save(journal)
            }
            if action == .purge { journal.batches[index].availableAfter = capacity(trashPath) }
            try state.save(journal)
        }
    }

    private func capacity(_ path: String) -> Int64? {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0 else { return nil }
        let result = UInt64(volume.f_bsize).multipliedReportingOverflow(by: volume.f_bavail)
        return result.overflow ? nil : Int64(exactly: result.partialValue)
    }
}

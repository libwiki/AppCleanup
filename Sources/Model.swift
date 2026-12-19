import AppKit
import Foundation
import SwiftUI

enum Confirmation: Identifiable {
    case move, moveLargeFiles, forceQuit, quitAndUninstall, result

    var id: String { title }
    var title: String {
        switch self {
        case .move: "移入废纸篓"
        case .forceQuit: "强制关闭应用"
        case .quitAndUninstall: "强制关闭并卸载"
        case .moveLargeFiles: "将所选大文件移入废纸篓"
        case .result: "本次清理结果"
        }
    }
    var message: String {
        switch self {
        case .move: "所选项目会先移入废纸篓。执行前会核对整目录的预览清单、文件身份和使用状态。"
        case .forceQuit: "强制关闭可能丢失未保存的工作。请核对下面要关闭的应用和进程。"
        case .quitAndUninstall: "强制关闭可能丢失未保存的工作。退出后，应用本体和能核实归属的文件会移入废纸篓。"
        case .moveLargeFiles: "只处理下列已勾选的文件。文件有变化或仍被进程占用时会跳过。"
        case .result: ""
        }
    }

    var isForceQuit: Bool { self == .forceQuit || self == .quitAndUninstall }
}

struct TreeRow: Identifiable {
    let candidate: Candidate
    let depth: Int
    var more = 0
    var id: String { more > 0 ? candidate.id + "/" : candidate.id }
}

struct ProjectReport {
    let rows: [ProjectStorageRow]
    let updated: Date
}

@MainActor
final class CleanupModel: ObservableObject {
    let paths: Paths
    let engine: CleanupEngine
    @Published var section = Section.apps
    @Published var query = ""
    @Published var chosen: String?
    @Published var selection: Set<String> = []
    @Published var sizeSort = false
    @Published var dropTargeted = false
    @Published private(set) var inventory: Inventory?
    @Published private(set) var journal = Journal()
    @Published private(set) var estimates: [String: Estimate] = [:]
    @Published private(set) var fullMeasurement: String?
    @Published private(set) var scanning = false
    @Published private(set) var actionName: String?
    @Published private(set) var preparingDirectories = false
    @Published var showsUpgradeAuthorization = false
    @Published private(set) var directoryReviews: [String: DirectoryReview] = [:]
    @Published private(set) var rankingProject: String?
    @Published private(set) var projectReports: [String: ProjectReport] = [:]
    @Published private(set) var largeFileScope: LargeFileScope?
    @Published private(set) var largeFileReport: LargeFileReport?
    @Published private(set) var largeFileVisited: Int?
    @Published private(set) var largeFileSelection: Set<String> = []
    @Published private(set) var largeFileMinimumMB = LargeFiles.defaultMinimumMB
    @Published private(set) var largeFileConfirmationRows: [LargeFileRow] = []
    @Published var confirmation: Confirmation?
    @Published private(set) var forceQuitRequest: ForceQuitRequest?
    @Published private(set) var quickTarget: Group?
    @Published var error: String?
    @Published private(set) var stateOK = true
    @Published private(set) var cleanupResult: Batch?
    @Published private(set) var reviewedSkipped: Set<String>?
    @Published private(set) var expanded: [String: Int] = [:]
    @Published private(set) var loadingFolders: Set<String> = []
    @Published private var children: [String: [Candidate]] = [:]
    private var scanner: ScanToken?
    private var sizer: ScanToken?
    private var treeRevision = UUID()
    private var reviewToken: ScanToken?
    private var rankToken: ScanToken?
    private var largeFileToken: ScanToken?

    init(paths: Paths, engine: CleanupEngine? = nil, initialSection: Section = .apps,
         simulateUpgradeAuthorization: Bool = false) {
        self.paths = paths
        self.engine = engine ?? CleanupEngine(paths: paths)
        self.section = initialSection
        if paths.inspectHost, let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            showsUpgradeAuthorization = UpgradeAuthorization.shouldShow(version: build,
                hasExistingState: Identity.read(self.engine.state.statePath) != nil)
        } else {
            showsUpgradeAuthorization = simulateUpgradeAuthorization
        }
    }

    var groups: [Group] {
        switch section {
        case .apps: inventory?.apps ?? []
        case .remnants: inventory?.remnants ?? []
        case .developer:
            (inventory?.developer ?? []) + preferences.projects.map { path in
                Group(id: projectID(path), name: leaf(path), subtitle: "项目目录 · " + prettyPath(path), app: nil,
                      bundles: [], helpers: [], candidates: [], review: nil)
            }
        case .components: inventory?.components ?? []
        case .preferences, .largeFiles: []
        }
    }

    var visibleGroups: [Group] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = groups.filter { group in
            text.isEmpty || group.name.localizedStandardContains(text) || group.subtitle.localizedStandardContains(text)
                || group.candidates.contains { $0.path.localizedStandardContains(text) }
        }
        guard sizeSort else { return matching }
        return matching.sorted {
            let first = total($0.candidates.map(\.id))?.total ?? -1
            let second = total($1.candidates.map(\.id))?.total ?? -1
            return first == second ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : first > second
        }
    }

    var selectedGroup: Group? { groups.first { $0.id == chosen } }
    var selectedProject: String? {
        guard section == .developer else { return nil }
        return preferences.projects.first { projectID($0) == chosen }
    }
    var mutationAvailable: Bool { actionName == nil && !scanning && stateOK }
    var selectableRootIDs: Set<String> {
        guard let group = selectedGroup, !section.readOnly else { return [] }
        return Set(group.candidates.filter { $0.blocked == nil && protectionReason($0) == nil }.map(\.id))
    }
    var rootsSelected: Bool { !selectableRootIDs.isEmpty && selection == selectableRootIDs }
    var selectedPaths: [String] {
        let top = selectedGroup?.candidates.filter { selection.contains($0.id) }.map(\.id) ?? []
        return top + selection.filter { !top.contains($0) }.sorted()
    }

    var selectedGroupAuthorizationPaths: Set<String> {
        guard let group = selectedGroup, section == .apps || section == .remnants else { return [] }
        var paths = Set(treeRows.filter { $0.candidate.removalIssue == .authorization }.map { $0.candidate.path })
        for (path, identity) in journal.deniedRemovals ?? [:]
            where group.candidates.contains(where: { inside(path, $0.path) }) && Identity.read(path) == identity {
            paths.insert(path)
        }
        return paths
    }

    func mayRequireRemovalAuthorization(_ path: String) -> Bool {
        paths.isAppDataContainer(path)
            || (inside(path, "/Applications") && path.lowercased().hasSuffix(".app"))
    }

    var preferences: CleanupPreferences { journal.preferences }

    var visibleLargeFiles: [LargeFileRow] {
        guard let report = largeFileReport else { return [] }
        let minimum = Int64(largeFileMinimumMB) * 1_000_000
        return Array(report.rows.prefix { $0.snapshot.allocatedBytes >= minimum })
    }

    var largeFileSelectedBytes: Int64 {
        visibleLargeFiles.filter { largeFileSelection.contains($0.id) }.reduce(0) { $0 + $1.snapshot.allocatedBytes }
    }

    func setLargeFileMinimum(_ minimum: Int) {
        guard LargeFiles.thresholds.contains(minimum) else { return }
        largeFileMinimumMB = minimum
        largeFileSelection.formIntersection(visibleLargeFiles.map(\.id))
    }

    func scanForLargeFiles(_ scope: LargeFileScope) {
        guard section == .largeFiles, actionName == nil, largeFileToken == nil else { return }
        let token = ScanToken()
        largeFileToken = token
        largeFileScope = scope
        largeFileReport = nil
        largeFileSelection = []
        largeFileVisited = 0
        let engine = engine
        let preferences = preferences
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { [weak self] in
                let report = LargeFiles.scan(scope, paths: engine.paths, preferences: preferences, token: token) { [weak self] count in
                    Task { @MainActor [weak self] in
                        guard self?.largeFileToken === token else { return }
                        self?.largeFileVisited = count
                    }
                }
                let eligible = report.rows.filter { $0.reason == nil }
                guard !token.cancelled, !eligible.isEmpty, let usage = try? engine.inspectUsage() else { return report }
                let occupied = usage.largeFileOccupations(Set(eligible.map { comparableLocalPath($0.path) }))
                let rows = report.rows.map { row in
                    var item = row
                    if item.reason == nil { item.reason = occupied[comparableLocalPath(item.path)] }
                    return item
                }
                return LargeFileReport(rows: rows, unreadable: report.unreadable)
            }.value
            guard let self, largeFileToken === token else { return }
            largeFileVisited = nil
            largeFileToken = nil
            largeFileReport = result
        }
    }

    func cancelLargeFileScan() {
        largeFileToken?.cancel()
        largeFileToken = nil
        largeFileVisited = nil
        largeFileScope = nil
    }

    func toggleLargeFile(_ row: LargeFileRow) {
        guard mutationAvailable, row.reason == nil else { return }
        if !largeFileSelection.insert(row.id).inserted { largeFileSelection.remove(row.id) }
    }

    func prepareLargeFileCleanup() {
        guard mutationAvailable, section == .largeFiles else { return }
        let rows = visibleLargeFiles.filter { $0.reason == nil && largeFileSelection.contains($0.id) }
        guard !rows.isEmpty else { return }
        largeFileConfirmationRows = rows
        confirmation = .moveLargeFiles
    }

    private func runLargeFileCleanup() {
        let rows = largeFileConfirmationRows
        guard section == .largeFiles, !rows.isEmpty else { return }
        largeFileConfirmationRows = []
        actionName = "正在移动所选大文件"
        let engine = engine
        Task {
            let result = await Task.detached(priority: .utility) {
                Result {
                    let id = try engine.moveLargeFiles(rows)
                    return try engine.batchResult(id)
                }
            }.value
            actionName = nil
            switch result {
            case .success(let batch): presentCleanupResult(batch)
            case .failure(let failure): error = failure.localizedDescription
            }
            refresh()
        }
    }

    private func projectID(_ path: String) -> String { "project:" + path }

    var treeRows: [TreeRow] {
        var rows: [TreeRow] = []
        func visit(_ candidate: Candidate, depth: Int) {
            rows.append(TreeRow(candidate: candidate, depth: depth))
            guard let limit = expanded[candidate.path], let contents = children[candidate.path] else { return }
            for child in contents.prefix(limit) { visit(child, depth: depth + 1) }
            if contents.count > limit { rows.append(TreeRow(candidate: candidate, depth: depth + 1, more: contents.count - limit)) }
        }
        for item in selectedGroup?.candidates ?? [] { visit(item, depth: 0) }
        return rows
    }

    func prettyPath(_ path: String) -> String {
        inside(path, paths.home) ? "~" + path.dropFirst(paths.home.count) : path
    }

    func total(_ ids: [String]) -> Estimate? {
        let values = ids.compactMap { estimates[$0] }
        guard !values.isEmpty || ids.isEmpty else { return nil }
        var result = Estimate()
        for value in values { result.add(value) }
        if values.count < ids.count { result.complete = false }
        return result
    }

    func navigate(_ new: Section) {
        guard actionName == nil else { return }
        if section == .largeFiles, new != .largeFiles, largeFileToken != nil { cancelLargeFileScan() }
        cancelProjectRanking()
        stopMeasurement()
        resetTree()
        section = new
        query = ""
        selection = []
        chosen = groups.first?.id
        measure()
    }

    func choose(_ id: String) {
        guard actionName == nil else { return }
        if id != chosen { cancelProjectRanking() }
        stopMeasurement()
        resetTree()
        chosen = id
        selection = []
        measure()
    }

    func updateSearchSelection() {
        let matching = visibleGroups.map(\.id)
        if let chosen, matching.contains(chosen) { return }
        guard actionName == nil else { return }
        cancelProjectRanking()
        stopMeasurement()
        resetTree()
        chosen = matching.first
        selection = []
        measure()
    }

    func toggle(_ id: String) {
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection = selection.filter { !inside($0, id) && !inside(id, $0) }
            selection.insert(id)
        }
    }

    func toggleAllRoots() {
        guard mutationAvailable, !selectableRootIDs.isEmpty else { return }
        selection = rootsSelected ? [] : selectableRootIDs
    }

    func prepareForceQuit(_ group: Group) {
        guard mutationAvailable, section == .apps || section == .remnants else { return }
        guard let request = stopRequest(group) else {
            error = "没有找到可核实的运行进程，请刷新后确认应用位置"
            refresh()
            return
        }
        forceQuitRequest = request
        confirmation = .forceQuit
    }

    func canStop(_ group: Group) -> Bool {
        mutationAvailable && stopRequest(group) != nil
    }

    private func stopRequest(_ group: Group) -> ForceQuitRequest? {
        guard let request = ForceQuitRequest.forGroup(group, running: runningApps(), paths: paths),
              group.app != nil || preferences.reason(for: request.app.path, bundles: group.bundles) == nil else { return nil }
        return request
    }

    func canQuickUninstall(_ group: Group) -> Bool {
        guard mutationAvailable else { return false }
        if let app = group.app {
            return !app.protected && preferences.reason(for: app.path, bundles: group.bundles) == nil
                && group.candidates.first(where: { $0.path == app.path })?.removalIssue == nil
        }
        return group.candidates.contains {
            $0.blocked == nil && preferences.reason(for: $0.path, bundles: group.bundles) == nil
        } || (group.currentlyRunning && group.candidates.contains { $0.removalIssue == nil } && canStop(group))
    }

    func requestQuickUninstall(_ group: Group) {
        guard canQuickUninstall(group) else { return }
        if group.app != nil || group.currentlyRunning, let request = stopRequest(group) {
            quickTarget = group
            forceQuitRequest = request
            confirmation = .quitAndUninstall
        } else {
            runQuickUninstall(group)
        }
    }

    private func runQuickUninstall(_ group: Group, quit: ForceQuitRequest? = nil) {
        guard mutationAvailable, quit != nil || canQuickUninstall(group) else { return }
        quickTarget = nil
        forceQuitRequest = nil
        actionName = quit == nil ? "正在卸载并清理残留" : "正在关闭并卸载应用"
        stopMeasurement()
        let engine = engine
        let estimates = estimates
        Task {
            do {
                if let quit { try await quit.execute() }
                let running = runningApps()
                let batch = try await Task.detached(priority: .utility) {
                    let id = try engine.quickUninstall(group, running: running, estimates: estimates)
                    return try engine.batchResult(id)
                }.value
                presentCleanupResult(batch)
            } catch {
                self.error = error.localizedDescription
            }
            actionName = nil
            refresh()
        }
    }

    private func runForceQuit() {
        guard let request = forceQuitRequest else { return }
        forceQuitRequest = nil
        actionName = "强制关闭应用"
        Task {
            do { try await request.execute() }
            catch { self.error = error.localizedDescription }
            actionName = nil
            refresh()
        }
    }

    func protectionReason(_ candidate: Candidate) -> String? {
        preferences.reason(for: candidate.path, bundles: selectedGroup?.bundles ?? [])
    }

    func expand(_ candidate: Candidate) {
        guard candidate.canExpand, !loadingFolders.contains(candidate.id) else { return }
        if expanded.removeValue(forKey: candidate.id) != nil { return }
        if children[candidate.id] != nil {
            expanded[candidate.id] = 100
            measure()
            return
        }
        let revision = treeRevision
        let journal = journal
        loadingFolders.insert(candidate.id)
        Task {
            let result = await Task.detached(priority: .utility) {
                Result { try candidate.children().map(journal.checkingRemovalAccess) }
            }.value
            guard treeRevision == revision else { return }
            loadingFolders.remove(candidate.id)
            switch result {
            case .success(let contents):
                children[candidate.id] = contents
                expanded[candidate.id] = 100
                measure()
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    func showMore(_ path: String) {
        expanded[path, default: 100] += 100
        measure()
    }

    private func resetTree() {
        treeRevision = UUID()
        children = [:]
        expanded = [:]
        loadingFolders = []
    }

    func selectServiceFiles(includePreferences: Bool) {
        guard let group = selectedGroup, group.app != nil else { return }
        let kinds: Set<Kind> = includePreferences ? [.cache, .log, .settings] : [.cache, .log]
        selection = Set(group.candidates.filter {
            kinds.contains($0.kind) && $0.blocked == nil && protectionReason($0) == nil
        }.map(\.id))
    }

    func updatePreferences(_ change: PreferenceChange, showResult: Bool = false) {
        guard mutationAvailable else { return }
        actionName = "更新扫描与保护设置"
        let engine = engine
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try engine.updatePreferences(change) }
            }.value
            actionName = nil
            switch result {
            case .success(let revised):
                journal = revised
                if case .inspectTrash = change {
                    section = .remnants
                    chosen = nil
                    query = ""
                } else if case .addProjects(let new) = change, let first = new.first {
                    section = .developer
                    chosen = projectID(first)
                    query = ""
                } else if case .removeProject(let path) = change {
                    projectReports.removeValue(forKey: path)
                } else if showResult, case .addLocations(let new) = change, let first = new.first {
                    if parent(first) == paths.home + "/.Trash", let app = AppIndex(paths: paths).readApplication(first) {
                        section = .remnants
                        chosen = knownFamily(app.bundle)?.bundles.first ?? app.bundle
                    } else {
                        section = .apps
                        chosen = first
                    }
                    query = ""
                }
                refresh()
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    func cancelScan() {
        scanner?.cancel()
        scanner = nil
        scanning = false
    }

    func refresh() {
        guard actionName == nil else { return }
        scanner?.cancel()
        cancelProjectRanking()
        stopMeasurement()
        resetTree()
        let token = ScanToken()
        scanner = token
        scanning = true
        selection = []
        estimates = [:]
        let running = runningApps()
        let engine = engine
        let previous = journal
        Task {
            let (snapshot, loaded, failure) = await Task.detached(priority: .userInitiated) {
                var loaded: Journal?
                var failure: String?
                do { loaded = try engine.reconcile() } catch { failure = error.localizedDescription }
                let state = loaded ?? previous
                var snapshot = scanInventory(paths: engine.paths, registry: state.registry,
                                             running: running, token: token, preferences: state.preferences)
                if !token.cancelled && !snapshot.remnants.isEmpty {
                    if let usage = try? engine.inspectUsage() {
                        snapshot.remnants = usage.reviewingResidues(snapshot.remnants, registry: snapshot.registry)
                    } else {
                        let issue = "暂时无法检查文件占用，请重新扫描"
                        for index in snapshot.remnants.indices {
                            snapshot.remnants[index].review = issue
                            snapshot.remnants[index].subtitle = snapshot.remnants[index].subtitle
                                .replacingOccurrences(of: "可清理", with: "无法核实占用")
                            for row in snapshot.remnants[index].candidates.indices {
                                if snapshot.remnants[index].candidates[row].blocked == nil {
                                    snapshot.remnants[index].candidates[row].blocked = issue
                                }
                            }
                        }
                    }
                }
                if !token.cancelled {
                    func checkPermissions(_ groups: [Group]) -> [Group] {
                        groups.map { group in
                            var checked = group
                            checked.candidates = checked.candidates.map(state.checkingRemovalAccess)
                            if checked.candidates.contains(where: { $0.removalIssue == .authorization }) {
                                checked.subtitle = checked.subtitle.replacingOccurrences(of: "可清理", with: "需要授权")
                            } else if !checked.candidates.isEmpty && checked.candidates.allSatisfy({ $0.removalIssue == .readOnly }) {
                                checked.subtitle = checked.subtitle.replacingOccurrences(of: "可清理", with: "只读位置")
                            }
                            return checked
                        }
                    }
                    snapshot.apps = checkPermissions(snapshot.apps)
                    snapshot.remnants = checkPermissions(snapshot.remnants)
                }
                if !token.cancelled, loaded != nil {
                    do {
                        try engine.saveObservations(snapshot.registry)
                        loaded = try engine.state.load()
                    } catch { failure = error.localizedDescription }
                }
                return (snapshot, loaded, failure)
            }.value
            guard self.scanner === token else { return }
            scanning = false
            scanner = nil
            let isInitialScan = inventory == nil
            inventory = snapshot
            if let loaded { journal = loaded }
            stateOK = failure == nil
            if let failure { error = failure }
            if selectedGroup == nil {
                if isInitialScan && section == .apps && !snapshot.remnants.isEmpty && snapshot.apps.isEmpty {
                    section = .remnants
                }
                chosen = groups.first?.id
            }
            measure()
        }
    }

    func measure() {
        guard fullMeasurement == nil else { return }
        sizer?.cancel()
        let token = ScanToken()
        sizer = token
        let selected = treeRows.filter { $0.more == 0 }.map(\.candidate)
        let extra = sizeSort ? visibleGroups.flatMap(\.candidates) : []
        var seen = Set<String>()
        let pending = (selected + extra).filter { estimates[$0.id] == nil && seen.insert($0.id).inserted }
        guard !pending.isEmpty else { return }
        Task {
            guard let mounts = await Task.detached(priority: .utility, operation: { mountPoints() }).value else { return }
            for item in pending where !token.cancelled {
                let value = await Task.detached(priority: .utility) {
                    estimate(item.path, mounts: mounts, cancelled: { token.cancelled })
                }.value
                guard !token.cancelled else { return }
                estimates[item.id] = value
            }
        }
    }

    func measureFully(_ candidate: Candidate) {
        guard !scanning, actionName == nil else { return }
        stopMeasurement()
        let token = ScanToken()
        sizer = token
        fullMeasurement = candidate.id
        Task {
            let value = await Task.detached(priority: .utility) {
                guard let mounts = mountPoints(), Identity.read(candidate.path) == candidate.identity else {
                    return Estimate(complete: false, readable: false)
                }
                return estimate(candidate.path, mounts: mounts, cancelled: { token.cancelled }, seconds: nil)
            }.value
            guard !token.cancelled else { return }
            estimates[candidate.id] = value
            fullMeasurement = nil
            measure()
        }
    }

    private func stopMeasurement() {
        sizer?.cancel()
        fullMeasurement = nil
    }

    func cancelFullMeasurement() {
        stopMeasurement()
        measure()
    }

    func rank(_ project: String) {
        guard actionName == nil, preferences.projects.contains(project) else { return }
        cancelProjectRanking()
        let token = ScanToken()
        rankToken = token
        rankingProject = project
        let home = paths.home
        Task {
            let result = await Task.detached(priority: .utility) {
                Result { try rankProjectStorage(project, home: home, cancelled: { token.cancelled }) }
            }.value
            guard rankToken === token else { return }
            rankingProject = nil
            rankToken = nil
            switch result {
            case .success(let rows): projectReports[project] = ProjectReport(rows: rows, updated: Date())
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    func cancelProjectRanking() {
        rankToken?.cancel()
        rankToken = nil
        rankingProject = nil
    }

    func prepareDirectoryConfirmation() {
        guard mutationAvailable else { return }
        let candidates = (selectedGroup?.candidates ?? []) + children.values.flatMap { $0 }
        let targets = candidates.filter { selection.contains($0.id) && $0.identity.isDirectory }

        directoryReviews = [:]
        guard !targets.isEmpty else { confirmation = .move; return }
        stopMeasurement()
        let token = ScanToken()
        reviewToken = token
        preparingDirectories = true
        actionName = "预览所选目录"
        Task {
            let reviews = await Task.detached(priority: .utility) {
                var result: [String: DirectoryReview] = [:]
                for target in targets where !token.cancelled {
                    result[target.id] = DirectoryReview.capture(path: target.path, identity: target.identity,
                                                               cancelled: { token.cancelled })
                }
                return result
            }.value
            guard reviewToken === token else { return }
            reviewToken = nil
            preparingDirectories = false
            actionName = nil
            directoryReviews = reviews
            confirmation = .move
        }
    }

    func cancelDirectoryPreparation() {
        guard preparingDirectories else { return }
        reviewToken?.cancel()
        reviewToken = nil
        preparingDirectories = false
        actionName = nil
    }

    func cancelConfirmation() {
        confirmation = nil
        forceQuitRequest = nil
        quickTarget = nil
        directoryReviews = [:]
        largeFileConfirmationRows = []
    }

    func recheckSkipped(afterAuthorization: Bool = false) {
        guard mutationAvailable, let batch = cleanupResult, batch.items.contains(where: { $0.status == .skipped }) else { return }
        let engine = engine
        let running = runningApps()
        actionName = "复查跳过项"
        reviewedSkipped = nil
        Task {
            let result = await Task.detached(priority: .utility) {
                Result { try engine.recheckSkipped(batch.id, running: running, afterAuthorization: afterAuthorization) }
            }.value
            actionName = nil
            switch result {
            case .success(let update):
                journal = update.journal
                cleanupResult = update.journal.batches.first { $0.id == batch.id }
                reviewedSkipped = update.ready
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    func recheckSelectedGroupAfterAuthorization() {
        let selected = selectedGroupAuthorizationPaths
        guard mutationAvailable, !selected.isEmpty else { return }
        let engine = engine
        actionName = "重新检查访问权限"
        Task {
            let result = await Task.detached(priority: .utility) {
                Result { try engine.clearRemovalDenials(selected) }
            }.value
            actionName = nil
            if case .failure(let failure) = result { error = failure.localizedDescription }
            refresh()
        }
    }

    var supportsFullDiskAccessLink: Bool {
        if #available(macOS 27.3, *) { return false }
        return true
    }

    func openPrivacySettings(fullDiskAccess: Bool = false) {
        let base = "x-apple.systempreferences:com.apple.preference.security"
        if fullDiskAccess, supportsFullDiskAccessLink,
           NSWorkspace.shared.open(URL(string: base + "?Privacy_AllFiles")!) { return }
        let privacy = URL(string: base + "?Privacy")!
        if !NSWorkspace.shared.open(privacy) {
            NSWorkspace.shared.open(url("/System/Applications/System Settings.app"))
        }
    }

    func retryReviewedItems() {
        guard mutationAvailable, let batch = cleanupResult, let ready = reviewedSkipped, !ready.isEmpty else { return }
        let engine = engine
        let running = runningApps()
        reviewedSkipped = nil
        actionName = "正在移动复查通过的项目"
        Task {
            let result = await Task.detached(priority: .utility) {
                Result {
                    try engine.retrySkipped(batch.id, selected: ready, running: running)
                    return try engine.batchResult(batch.id)
                }
            }.value
            actionName = nil
            switch result {
            case .success(let batch): presentCleanupResult(batch)
            case .failure(let failure): error = failure.localizedDescription
            }
            refresh()
        }
    }

    func dismissCleanupResult() {
        guard let id = cleanupResult?.id, actionName == nil else { return }
        cleanupResult = nil
        reviewedSkipped = nil
        confirmation = nil
        let engine = engine
        Task.detached(priority: .utility) { try? engine.discardResult(id) }
    }

    private func presentCleanupResult(_ batch: Batch) {
        if batch.groupID == LargeFiles.batchGroup, let report = largeFileReport {
            let changes = Dictionary(uniqueKeysWithValues: batch.items.map { ($0.id, $0) })
            let rows = report.rows.compactMap { row -> LargeFileRow? in
                guard let change = changes[row.id] else { return row }
                if change.status == .trashed { return nil }
                var item = row
                if !change.detail.isEmpty { item.reason = change.detail }
                return item
            }
            largeFileReport = LargeFileReport(rows: rows, unreadable: report.unreadable)
            largeFileSelection = []
        }
        cleanupResult = batch
        reviewedSkipped = nil
        confirmation = .result
    }

    func run(_ action: Confirmation) {
        guard mutationAvailable else { return }
        switch action {
        case .moveLargeFiles: runLargeFileCleanup(); return
        case .forceQuit: runForceQuit(); return
        case .quitAndUninstall:
            if let group = quickTarget, let request = forceQuitRequest { runQuickUninstall(group, quit: request) }
            return
        case .result: return
        case .move: break
        }
        guard let group = selectedGroup else { return }
        let engine = engine
        let selected = selection
        let selectedChildren = children.values.flatMap { $0 }.filter { selected.contains($0.id) }
        let completeUninstall = !group.privacyIdentifiers.isEmpty && selectableRootIDs.isSubset(of: selected)
            && (group.app.map { selected.contains($0.path) } ?? true)
        let estimates = estimates
        let reviews = directoryReviews
        directoryReviews = [:]
        let running = runningApps()
        actionName = action.title
        stopMeasurement()
        Task {
            let result = await Task.detached(priority: .utility) {
                Result {
                    let id = try engine.move(group: group, selected: selected, estimates: estimates, running: running,
                                             children: selectedChildren, directoryReviews: reviews,
                                             resetAppPermissions: completeUninstall)
                    return try engine.batchResult(id)
                }
            }.value
            actionName = nil
            switch result {
            case .success(let batch): presentCleanupResult(batch)
            case .failure(let failure): error = failure.localizedDescription
            }
            refresh()
        }
    }

    func reveal(_ path: String) {
        if Identity.read(path) != nil {
            NSWorkspace.shared.activateFileViewerSelecting([url(path)])
        } else if Identity.read(parent(path)) != nil {
            NSWorkspace.shared.activateFileViewerSelecting([url(parent(path))])
        }
    }
}

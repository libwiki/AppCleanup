import AppKit
import Darwin
import Foundation

@main
struct Verify {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw CleanupError("FAIL: " + message) }
        print("PASS: " + message)
    }

    @MainActor static func main() async {
        if CommandLine.arguments.contains("--force-quit-test-fixture") {
            NSApplication.shared.setActivationPolicy(.accessory)
            NSApplication.shared.run()
            return
        }
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    static func run() async throws {
        if CommandLine.arguments.contains("--audit") {
            let snapshot = scanInventory(paths: .live, registry: Registry(), running: runningApps(), token: ScanToken())
            print("Read-only host scan: \(snapshot.apps.count) apps, \(snapshot.remnants.count) residue groups, \(snapshot.developer.count) developer groups, \(snapshot.incomplete.count) unreadable roots.")
            try check(!snapshot.apps.isEmpty, "host application inventory")
            try check(snapshot.developer.flatMap(\.candidates).allSatisfy { $0.blocked != nil }, "developer resources locked")
            try check(snapshot.components.flatMap(\.candidates).allSatisfy { $0.blocked != nil }, "launch items and extensions locked")
            let usage = try Usage.live()
            try check(!usage.openFiles.isEmpty && !usage.programs.isEmpty, "native process and file-usage observation")
            return
        }

        try inventoryCases()
        try inferredRemnantCases()
        try bundledUninstallCases()
        try quickUninstallCases()
        try completeUninstallCases()
        try figmaResidueCases()
        try residueOccupancyCases()
        try removalAuthorizationCases()
        try upgradeAuthorizationCases()
        try sizeCases()
        try cleanupCases()
        try recheckCases()
        try batchUsageCases()
        try expandedFeatureCases()
        try projectStorageCases()
        try largeFileCases()
        try directoryReviewCases()
        try interruptionCase()
        try nativeTrashCase()
        try await forceQuitCase()
    }

    static func bundledUninstallCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "local.example.bundledhelpers"
        let app = try Fixtures.app("Bundled helpers", id: id, paths: paths)
        try Fixtures.file(app + "/Contents/Library/LaunchServices/helper")
        try Fixtures.file(app + "/Contents/Library/LoginItems/login-agent")
        let cache = try Fixtures.file(paths.library("Caches/" + id + "/data"))
        let scan = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken())
        let group = scan.apps.first { $0.id == app }!
        try check(group.app?.hasBundledComponents == true && group.app?.protected == false
                  && group.candidates.first { $0.id == app }?.blocked == nil,
                  "a third-party bundle with vendor helpers remains manually selectable")
        let running = Running(bundle: id, path: app, executable: app + "/Contents/MacOS/test", pid: 8451)
        let active = scanInventory(paths: paths, registry: Registry(), running: [running], token: ScanToken())
        try check(active.apps.first { $0.id == app }?.candidates.first { $0.id == app }?.blocked?.contains("PID 8451") == true,
                  "vendor bundles still respect the running-process guard")
        let engine = Fixtures.engine(paths)
        let move = try engine.fixtureMove(group: group, selected: [app, parent(cache)], estimates: [:], running: [])
        let batch = try engine.state.load().batches.first { $0.id == move }!
        try check(batch.items.count == 2 && batch.items.allSatisfy { $0.status == .trashed },
                  "manual confirmation moves the third-party bundle and selected cache together")
    }

    static func largeFileCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let folder = paths.home + "/Downloads"
        let selected = try Fixtures.file(folder + "/selected.zip", size: 65_536)
        let unselected = try Fixtures.file(folder + "/nested/unselected.tar", size: 32_768)
        let movie = try Fixtures.file(folder + "/movie.mov", size: 24_576)
        let chip = try Fixtures.file(folder + "/virtual.vmdk", size: 20_480)
        let dump = try Fixtures.file(folder + "/backup.sql.gz", size: 16_384)
        let changed = try Fixtures.file(folder + "/changed.tar", size: 12_288)
        let database = try Fixtures.file(folder + "/database.data", size: 8_192)
        let sparse = try Fixtures.file(folder + "/sparse-test.bin", size: 0)
        let outside = try Fixtures.file(paths.home + "/other/not-in-selected-directory.zip", size: 32_768)
        let protected = try Fixtures.file(folder + "/protected.tar", size: 12_288)
        let app = try Fixtures.file(folder + "/Embedded.app/Contents/Resources/fixture.bin")
        let symlink = folder + "/outside-link"
        try files.createSymbolicLink(atPath: symlink, withDestinationPath: parent(outside))
        let trashed = try Fixtures.file(paths.home + "/.Trash/old.zip", size: 65_536)

        let db = try FileHandle(forWritingTo: url(database))
        try db.write(contentsOf: Data("SQLite format 3\0".utf8))
        try db.close()
        let sparseHandle = try FileHandle(forWritingTo: url(sparse))
        try sparseHandle.truncate(atOffset: 5_000_000_000)
        try sparseHandle.close()

        let fakeUsage = Usage(openFiles: [2933: [movie]], commandNames: [2933: "Video Test"])
        let engine = Fixtures.engine(paths, usage: { fakeUsage })
        var preferences = CleanupPreferences()
        preferences.protectedPaths.insert(protected)
        let report = LargeFiles.scan(.folders([folder, folder + "/nested"]), paths: paths, preferences: preferences,
                                     minimumBytes: 8_192, token: ScanToken())
        let rows = Dictionary(uniqueKeysWithValues: report.rows.map { ($0.path, $0) })
        let sizes = report.rows.map { $0.snapshot.allocatedBytes }
        try check(LargeFiles.defaultMinimumMB == 200 && sizes == sizes.sorted(by: >)
                  && rows[selected] != nil && rows[unselected] != nil && rows[sparse] == nil
                  && rows[outside] == nil && !rows.keys.contains(where: { inside($0, symlink) }),
                  "folder scan sorts allocated bytes and excludes sparse holes, symlinks and paths outside its scope")
        try check(rows[chip]?.reason?.contains("虚拟机") == true && rows[dump]?.reason?.contains("数据库") == true
                  && rows[database]?.reason?.contains("数据库") == true && rows[app]?.reason != nil
                  && rows[protected]?.reason?.contains("保护名单") == true,
                  "VM disks, database files and backups, package contents and protected paths are read-only")
        let disk = LargeFiles.scan(.wholeDisk, paths: paths, preferences: preferences, minimumBytes: 8_192, token: ScanToken())
        try check(disk.rows.contains { $0.id == outside } && !disk.rows.contains { $0.id == trashed },
                  "isolated whole-disk scan includes other directories and excludes the Trash")
        let token = ScanToken()
        token.cancel()
        try check(LargeFiles.scan(.wholeDisk, paths: paths, preferences: preferences, minimumBytes: 1, token: token).rows.isEmpty,
                  "large-file scanning honors cancellation before traversal")
        try check(fakeUsage.largeFileOccupations([movie, selected])[movie]?.contains("Video Test（PID 2933）") == true,
                  "large-file results can label an occupied path with the process name and PID")

        _ = try engine.updatePreferences(.protectPath(protected))
        let edited = try FileHandle(forWritingTo: url(changed))
        try edited.write(contentsOf: Data([0x00]))
        try edited.close()
        let forged = [chip, dump, database, protected].map { path in
            LargeFileRow(path: path, snapshot: rows[path]!.snapshot, reason: nil)
        }
        let id = try engine.moveLargeFiles([rows[selected]!, rows[movie]!, rows[changed]!] + forged)
        let batch = try engine.state.load().batches.first { $0.id == id }!
        try check(batch.items.first?.status == .trashed && batch.items.first?.largeFile == rows[selected]?.snapshot
                  && batch.items.dropFirst().allSatisfy { $0.status == .skipped }
                  && batch.items.first { $0.id == movie }?.detail.contains("PID 2933") == true
                  && batch.items.first { $0.id == changed }?.detail.contains("变化") == true
                  && Identity.read(unselected) != nil && Identity.read(database) != nil,
                  "cleanup saves the confirmed snapshot and skips late edits, occupation and unsafe file types")
        let recheck = try engine.recheckSkipped(id, running: [])
        try check(recheck.ready.isEmpty, "history cannot retry a changed or protected large file from a stale scan")
        try engine.finalize(id, selected: [selected], action: .restore)
        try check(Identity.read(selected) != nil, "large-file cleanup supports restore from history")
    }

    static func inferredRemnantCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "local.example.inferred"
        let cache = try Fixtures.file(paths.library("Caches/" + id + "/data"))
        let preference = try Fixtures.file(paths.library("Preferences/" + id + ".plist"))
        try Fixtures.file(paths.library("HTTPStorages/" + id + "/data"))
        try Fixtures.file(paths.library("Preferences/com.apple.example-remain.plist"))
        try Fixtures.file(paths.library("Logs/com.apple.example-remain/data"))
        let before = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken())
        let group = before.remnants.first { $0.id == id }!
        try check(group.subtitle.contains("应用名称未识别") && group.candidates.count == 3
                  && group.candidates.allSatisfy { $0.blocked == nil },
                  "exact ID remnants across several folders can be selected without inventing an app name")
        try check(!before.remnants.contains { $0.id.hasPrefix("com.apple.") },
                  "Apple identifiers are excluded from inferred residue confirmation")

        let engine = Fixtures.engine(paths)
        let denied = try engine.updatePreferences(.protectApp(id))
        let protected = scanInventory(paths: paths, registry: denied.registry, running: [], token: ScanToken(), preferences: denied.preferences)
        try check(!protected.remnants.contains { $0.id == id }, "protected residue does not appear as selectable")
        _ = try engine.updatePreferences(.unprotectApp(id))
        let journal = try engine.state.load()

        let related = try Fixtures.app("Related", id: id + ".beta", paths: paths)
        let conflict = scanInventory(paths: paths, registry: journal.registry, running: [], token: ScanToken(), onlyBundles: [id])
        try check(!conflict.remnants.contains { $0.id == id }, "a related installation invalidates previously inferred eligibility")
        let blocked = try engine.fixtureMove(group: group, selected: [parent(cache)], estimates: [:], running: [])
        let blockedBatch = try engine.state.load().batches.first { $0.id == blocked }!
        try check(blockedBatch.items.first?.status == .skipped && Identity.read(cache) != nil,
                  "preflight blocks a related installation appearing after manual review")
        try files.removeItem(at: url(related))
        let otherRoot = paths.library("HTTPStorages/" + id)
        let move = try engine.fixtureMove(group: group, selected: [parent(cache), otherRoot], estimates: [:], running: [])
        let moved = try engine.state.load().batches.first { $0.id == move }!
        try check(moved.items.count == 2 && moved.items.allSatisfy { $0.status == .trashed }
                  && Identity.missing(cache) && Identity.read(preference) != nil,
                  "only explicitly selected residue is moved")
        let remaining = scanInventory(paths: paths, registry: try engine.state.load().registry, running: [],
                                      token: ScanToken(), onlyBundles: [id])
        try check(remaining.remnants.first { $0.id == id }?.candidates.map(\.path) == [preference],
                  "the last exact residue remains selectable after a partial cleanup")
    }

    static func quickUninstallCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "local.example.quickuninstall"
        let app = try Fixtures.app("Quick uninstall", id: id, paths: paths)
        let other = try Fixtures.app("Other app", id: "local.example.other", paths: paths)
        let cache = try Fixtures.file(paths.library("Caches/" + id + "/data"))
        let preference = try Fixtures.file(paths.library("Preferences/" + id + ".plist"))
        let initial = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken())
        let group = initial.apps.first { $0.id == app }!
        let occupied = Fixtures.engine(paths, usage: { Usage(programs: [1933: app + "/Contents/MacOS/Test"]) })
        let blockedID = try occupied.quickUninstall(group, running: [], estimates: [:])
        let blocked = try occupied.state.load().batches.first { $0.id == blockedID }!
        try check(blocked.items.count == 3 && blocked.items.allSatisfy { $0.status == .skipped }
                  && Identity.read(app) != nil && Identity.read(cache) != nil && Identity.read(preference) != nil,
                  "quick uninstall preserves associated data when the application is in use")

        let engine = Fixtures.engine(paths)
        _ = try engine.updatePreferences(.protectPath(preference))
        let batchID = try engine.quickUninstall(group, running: [], estimates: [:])
        let batch = try engine.state.load().batches.first { $0.id == batchID }!
        try check(Set(batch.items.map(\.id)) == [app, parent(cache)] && batch.items.allSatisfy { $0.status == .trashed }
                  && Identity.read(other) != nil && Identity.read(preference) != nil,
                  "quick uninstall moves only the selected application's bundle and eligible residue")

        let residueID = "local.removed.quickresidue"
        let residue = try Fixtures.file(paths.library("Caches/" + residueID + "/data"))
        let settings = try Fixtures.file(paths.library("Preferences/" + residueID + ".plist"))
        let journal = try engine.state.load()
        let snapshot = scanInventory(paths: paths, registry: journal.registry, running: [], token: ScanToken(),
                                     preferences: journal.preferences)
        let leftovers = snapshot.remnants.first { $0.id == residueID }!
        let installed = try Fixtures.app("Reinstalled", id: residueID, paths: paths)
        try check((try? engine.quickUninstall(leftovers, running: [], estimates: [:])) == nil
                  && Identity.read(residue) != nil && Identity.read(settings) != nil,
                  "quick residue cleanup refuses a late reinstall")
        try files.removeItem(at: url(installed))
        let residueBatchID = try engine.quickUninstall(leftovers, running: [], estimates: [:])
        let residueBatch = try engine.state.load().batches.first { $0.id == residueBatchID }!
        try check(Set(residueBatch.items.map(\.id)) == [parent(residue), settings]
                  && residueBatch.items.allSatisfy { $0.status == .trashed } && Identity.read(other) != nil,
                  "quick residue cleanup moves only the confirmed group's eligible files")
    }

    static func completeUninstallCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "local.example.uninstall"
        let helperID = "local.example.Uninstall-Helper"
        let app = try Fixtures.app("Uninstall Fixture", id: id, paths: paths)
        let helper = try Fixtures.app("Login Helper", id: helperID, paths: paths)
        let loginItems = app + "/Contents/Library/LoginItems"
        try files.createDirectory(atPath: loginItems, withIntermediateDirectories: true)
        let bundled = loginItems + "/" + leaf(helper)
        try files.moveItem(at: url(helper), to: url(bundled))
        let program = try Fixtures.file(bundled + "/Contents/MacOS/Helper")
        let main = try Fixtures.file(paths.library("Preferences/ByHost/" + id + "." + UUID().uuidString + ".plist"))
        let helperCache = try Fixtures.file(paths.library("Caches/" + helperID + "/data"))
        let agent = try Fixtures.file(paths.library("LaunchAgents/" + helperID + ".plist"), size: 0)
        let launchConfig = try PropertyListSerialization.data(
            fromPropertyList: ["Label": helperID, "ProgramArguments": [program]], format: .xml, options: 0)
        try launchConfig.write(to: url(agent))
        let unrelated = try Fixtures.file(paths.library("Caches/local.example.other/keep"))
        let engine = Fixtures.engine(paths, resetPrivacy: { identifier in
            if identifier != id { throw CleanupError("Test authorization unavailable") }
        })
        let inventory = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken())
        let group = inventory.apps.first { $0.id == app }!
        try check(Set(group.candidates.map(\.path)) == [app, main, parent(helperCache), agent],
                  "full uninstall includes a bundled helper, a per-host preference and a verified user launch agent")
        let batchID = try engine.quickUninstall(group, running: [], estimates: [:])
        let result = try engine.batchResult(batchID)
        let refreshed = scanInventory(paths: paths, registry: try engine.state.load().registry, running: [], token: ScanToken())
        try check(result.items.allSatisfy { $0.status == .trashed } && result.privacyFailures == [helperID]
                  && !refreshed.remnants.contains { $0.id == id || $0.id == helperID.lowercased() } && Identity.read(unrelated) != nil,
                  "verified files move in one batch and permission failures are reported without touching unrelated data")
        try engine.discardResult(batchID)
        try check((try? engine.batchResult(batchID)) == nil && result.items.allSatisfy { $0.destination != nil },
                  "dismissing the operation result can drop its metadata without removing trash files")
    }

    static func figmaResidueCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let support = paths.library("Application Support/Figma")
        let helperPath = support + "/FigmaAgent.app"
        let helperID = "com.figma.agent"
        let staged = try Fixtures.app("Font helper", id: helperID, paths: paths)
        try files.createDirectory(atPath: support, withIntermediateDirectories: true)
        try files.moveItem(at: url(staged), to: url(helperPath))
        let executable = try Fixtures.file(helperPath + "/Contents/MacOS/figma_agent")
        let cache = try Fixtures.file(paths.library("Caches/" + helperID + "/cache.db"))
        let running = Running(bundle: helperID, path: helperPath, executable: executable, pid: 8299,
                              name: "Figma Agent", launchDate: Date())
        let initial = scanInventory(paths: paths, registry: Registry(), running: [running], token: ScanToken())
        let group = initial.remnants.first { $0.id == "com.figma.desktop" }!
        try check(group.currentlyRunning && group.candidates.allSatisfy { $0.blocked?.contains("PID 8299") == true },
                  "the independently running Figma font helper locks its residue before selection")
        try check(ForceQuitRequest.forGroup(group, running: [running], paths: paths)?.targets.map(\.pid) == [8299],
                  "the residue stop action attaches only to the verified font helper at its own path")
        let engine = Fixtures.engine(paths)
        try check((try? engine.quickUninstall(group, running: [running], estimates: [:])) == nil && Identity.read(executable) != nil,
                  "a running font helper cannot be removed")
        let other = try Fixtures.app("Different helper copy", id: helperID, paths: paths)
        let shared = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken())
        try check(!shared.remnants.contains { $0.id == group.id }, "a different installed helper keeps its data out of residue")
        try files.removeItem(at: url(other))
        let id = try engine.quickUninstall(group, running: [], estimates: [:])
        let batch = try engine.batchResult(id)
        try check(Set(batch.items.map(\.id)) == [support, parent(cache)] && batch.items.allSatisfy { $0.status == .trashed },
                  "the released font helper and its cache are cleaned in one batch")
    }

    static func residueOccupancyCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "com.selectionfixtures.retired"
        let former = try Fixtures.app("Removed app", id: id, paths: paths)
        let app = AppIndex(paths: paths).readApplication(former)!
        var registry = Registry()
        registry.observe(app)
        try files.removeItem(at: url(former))
        let support = paths.library("Application Support/" + id)
        let openData = try Fixtures.file(support + "/data")
        let idle = try Fixtures.file(paths.library("Preferences/" + id + ".plist"))
        let helperID = "com.selectionfixtures.background"
        let staged = try Fixtures.app("Owned helper", id: helperID, paths: paths)
        let helper = support + "/" + leaf(staged)
        try files.moveItem(at: url(staged), to: url(helper))
        let executable = try Fixtures.file(helper + "/Contents/MacOS/Helper")
        let running = Running(bundle: helperID, path: helper, executable: executable, pid: 1734,
                              name: "Owned helper", launchDate: Date())
        let browserPath = try Fixtures.app("Other browser", id: "com.other.browser", paths: paths)
        let browserProgram = try Fixtures.file(browserPath + "/Contents/MacOS/Browser")
        let browser = Running(bundle: "com.other.browser", path: browserPath, executable: browserProgram,
                              pid: 1735, name: "Browser", launchDate: Date())
        let observed = scanInventory(paths: paths, registry: registry, running: [running, browser], token: ScanToken())
        let usage = Usage(openFiles: [1735: [openData]], programs: [1734: executable, 1735: browserProgram])
        let group = usage.reviewingResidues(observed.remnants, registry: registry).first { $0.id == id }!
        try check(group.currentlyRunning && group.candidates.first { $0.path == support }?.blocked?.contains("PID 1735") == true
                  && group.candidates.first { $0.path == idle }?.blocked == nil,
                  "one residue snapshot reports other apps holding a file while keeping unrelated idle items selectable")
        try check(ForceQuitRequest.forGroup(group, running: [running, browser], paths: paths)?.targets.map(\.pid) == [1734]
                  && ForceQuitRequest.forGroup(group, running: [browser], paths: paths) == nil,
                  "residue stopping works without a catalog entry and does not target another app reading its data")

        let exact = try Fixtures.app("Bundled ID helper", id: id + ".helper", paths: paths)
        let exactHelper = support + "/" + leaf(exact)
        try files.moveItem(at: url(exact), to: url(exactHelper))
        let exactExecutable = try Fixtures.file(exactHelper + "/Contents/MacOS/Helper")
        let exactRunning = Running(bundle: id + ".helper", path: exactHelper, executable: exactExecutable,
                                   pid: 1736, name: "Exact helper", launchDate: Date())
        let scan = scanInventory(paths: paths, registry: registry, running: [exactRunning], token: ScanToken())
        let locked = scan.remnants.first { $0.id == id }
        try check(locked?.currentlyRunning == true && locked?.candidates.allSatisfy { $0.blocked != nil } == true,
                  "an exactly related login helper inside a verified residue stays visible and locked")
    }

    static func removalAuthorizationCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "local.permissiontest.widget"
        let container = paths.library("Containers/" + id)
        let existing = try Fixtures.file(container + "/Data/entry")
        let external = try Fixtures.file(paths.home + "/Personal/keep")
        try files.createSymbolicLink(atPath: container + "/Data/Documents", withDestinationPath: parent(external))
        let idle = try Fixtures.file(paths.library("Preferences/" + id + ".plist"))
        try check(paths.isAppDataContainer(container) && paths.isAppDataContainer(existing)
                  && paths.isAppDataContainer(paths.library("Group Containers/" + id))
                  && !paths.isAppDataContainer(idle) && !paths.isAppDataContainer(paths.library("Containers Backup/" + id)),
                  "only protected application container paths get the Full Disk Access guide")
        let probe = BatchProbe()
        let engine = CleanupEngine(paths: paths, inspectUsage: { Usage() }, trash: { source in
            if source == container && probe.observe() == 1 {
                throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue,
                              userInfo: [NSUnderlyingErrorKey: POSIXError(.EPERM)])
            }
            let destination = paths.home + "/.Trash/" + UUID().uuidString + "-" + leaf(source)
            try files.moveItem(at: url(source), to: url(destination))
            return destination
        })
        let inventory = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken())
        let group = inventory.remnants.first { $0.id == id }!
        let operation = try engine.fixtureMove(group: group, selected: [container, idle], estimates: [:], running: [])
        let batch = try engine.batchResult(operation)
        let initial = try engine.state.load()
        let denied = initial.checkingRemovalAccess(group.candidates.first { $0.path == container }!)
        try check(denied.removalIssue == .authorization && denied.blocked != nil
                  && batch.items.first { $0.id == container }?.status == .skipped
                  && Identity.read(existing) != nil && Identity.missing(idle),
                  "a native denial discovered at move time becomes a visible authorization requirement for the same folder")
        let before = try engine.recheckSkipped(operation, running: [])
        try check(before.ready.isEmpty && probe.calls == 1, "ordinary recheck keeps a denied target locked without retrying the move")
        let after = try engine.recheckSkipped(operation, running: [], afterAuthorization: true)
        try check(after.ready == [container] && probe.calls == 1, "authorization recheck permits only an explicit retry and moves no files")
        try engine.retrySkipped(operation, selected: after.ready, running: [])
        let result = try engine.batchResult(operation)
        try check(result.items.allSatisfy { $0.status == .trashed } && Identity.missing(container)
                  && Identity.read(external) != nil && probe.calls == 2,
                  "a confirmed permission retry moves the container without touching its external links")
    }

    static func upgradeAuthorizationCases() throws {
        let domain = "local.appcleanuptest.upgrade." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        try check(UpgradeAuthorization.shouldShow(version: "13", hasExistingState: true, defaults: defaults),
                  "the first startup after upgrading from a version without signing records offers authorization")
        try check(defaults.string(forKey: "authorization.lastSigningRequirement") != nil,
                  "the running build records its macOS signing requirement")
        try check(!UpgradeAuthorization.shouldShow(version: "14", hasExistingState: true, defaults: defaults),
                  "a build that satisfies the previous signing requirement does not show an authorization reminder")
        defaults.set("identifier \"local.appcleanuptest.different\"", forKey: "authorization.lastSigningRequirement")
        try check(UpgradeAuthorization.shouldShow(version: "14", hasExistingState: true, defaults: defaults),
                  "a different signing identity is caught even when the build number is unchanged")
        try check(!UpgradeAuthorization.shouldShow(version: "14", hasExistingState: true, defaults: defaults),
                  "the signing change reminder appears only once for that build")
        defaults.removePersistentDomain(forName: domain)
        try check(!UpgradeAuthorization.shouldShow(version: "13", hasExistingState: false, defaults: defaults),
                  "a fresh install does not ask for Full Disk Access on startup")
    }

    @MainActor static func forceQuitCase() async throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "local.appcleanuptest.forcequit.p" + UUID().uuidString.lowercased()

        func makeApplication(_ name: String, bundle: String, inside owner: String? = nil) throws -> String {
            let source = try Fixtures.app(name, id: bundle, paths: paths)
            let path: String
            if let owner {
                let loginItems = owner + "/Contents/Library/LoginItems"
                try files.createDirectory(atPath: loginItems, withIntermediateDirectories: true)
                path = loginItems + "/" + leaf(source)
                try files.moveItem(at: url(source), to: url(path))
            } else {
                path = source
            }
            let executable = path + "/Contents/MacOS/Fixture"
            try files.createDirectory(atPath: parent(executable), withIntermediateDirectories: true)
            try files.copyItem(at: url(CommandLine.arguments[0]), to: url(executable))
            let info = path + "/Contents/Info.plist"
            var metadata = try PropertyListSerialization.propertyList(from: Data(contentsOf: url(info)), options: [], format: nil)
                as? [String: Any] ?? [:]
            metadata["CFBundleExecutable"] = "Fixture"
            metadata["LSUIElement"] = true
            try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0).write(to: url(info))
            let signer = Process()
            signer.executableURL = url("/usr/bin/codesign")
            signer.arguments = ["--force", "--sign", "-", path]
            signer.standardError = FileHandle.nullDevice
            try signer.run()
            signer.waitUntilExit()
            guard signer.terminationStatus == 0 else { throw CleanupError("Unable to sign this isolated test application") }
            return path
        }

        func launch(_ path: String) async throws -> NSRunningApplication {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.createsNewApplicationInstance = true
            config.arguments = ["--force-quit-test-fixture"]
            return try await NSWorkspace.shared.openApplication(at: url(path), configuration: config)
        }

        let firstPath = try makeApplication("Force Quit Test One", bundle: id)
        let secondPath = try makeApplication("Force Quit Test Two", bundle: id)
        let first = try await launch(firstPath)
        defer { if !first.isTerminated { first.forceTerminate() } }
        let second = try await launch(secondPath)
        defer { if !second.isTerminated { second.forceTerminate() } }
        guard let app = AppIndex(paths: paths).readApplication(firstPath),
              let request = ForceQuitRequest(app: app, running: [Running(first), Running(second)]) else {
            throw CleanupError("Could not identify the running test application")
        }
        try check(request.targets.map(\.pid) == [Int(first.processIdentifier)],
                  "force quit selection isolates the exact bundle even when another copy has the same ID")
        let residue = Group(id: id, name: id, subtitle: "", app: nil, bundles: [id], helpers: [],
                            candidates: [], review: nil)
        try check(ForceQuitRequest.forGroup(residue, running: [], paths: paths) == nil
                  && ForceQuitRequest.forGroup(residue, running: [Running(first), Running(second)], paths: paths) == nil
                  && ForceQuitRequest.forGroup(residue, running: [Running(first)], paths: paths) == nil,
                  "residue shortcuts without an owned path cannot stop an application copy")
        var stale = Running(first)
        stale.launchDate = stale.launchDate?.addingTimeInterval(-30)
        let staleRequest = ForceQuitRequest(app: app, running: [stale])!
        var refused = false
        do { try await staleRequest.execute() }
        catch { refused = error.localizedDescription.contains("身份已变化") }
        try check(refused && !first.isTerminated && !second.isTerminated,
                  "stale PID identity is refused without stopping either application")
        try await request.execute()
        try check(first.isTerminated && !second.isTerminated,
                  "confirmed native force quit closes only the intended isolated application")

        let ownerID = id + ".owner"
        let owner = try Fixtures.app("Background Helper Owner", id: ownerID, paths: paths)
        let helperPath = try makeApplication("Background Login Helper", bundle: ownerID + "-helper", inside: owner)
        let cache = try Fixtures.file(paths.library("Caches/" + ownerID + "/test"))
        let runner = Process()
        runner.executableURL = url(helperPath + "/Contents/MacOS/Fixture")
        runner.arguments = ["--force-quit-test-fixture"]
        try runner.run()
        defer { if runner.isRunning { runner.terminate() } }
        let pid = runner.processIdentifier
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        var observed: NSRunningApplication?
        while observed == nil, runner.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
            if let application = NSRunningApplication(processIdentifier: pid),
               application.bundleURL?.resolvingSymlinksInPath().path == helperPath {
                observed = application
            } else {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        guard let helper = observed else { throw CleanupError("Could not observe the isolated login helper") }
        let running = [Running(helper), Running(second)]
        let inventory = scanInventory(paths: paths, registry: Registry(), running: running, token: ScanToken())
        guard let group = inventory.apps.first(where: { $0.id == owner }),
              let helperRequest = ForceQuitRequest.forGroup(group, running: running, paths: paths) else {
            throw CleanupError("Could not verify the isolated login helper")
        }
        try check(group.currentlyRunning && helperRequest.targets.map(\.pid) == [Int(pid)],
                  "a bundled login helper is a verifiable stop target even when its parent app is closed")
        try await helperRequest.execute()
        try check(helper.isTerminated && !second.isTerminated,
                  "helper-only force quit keeps an unrelated running app intact")
        let engine = Fixtures.engine(paths)
        let batchID = try engine.quickUninstall(group, running: runningApps(), estimates: [:])
        let batch = try engine.state.load().batches.first { $0.id == batchID }!
        try check(batch.items.count == 2 && batch.items.allSatisfy { $0.status == .trashed }
                  && Identity.missing(cache) && Identity.read(secondPath) != nil,
                  "uninstall can proceed after the bundled helper exits")
    }

    static func projectStorageCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let project = paths.home + "/project"
        let target = try Fixtures.file(project + "/target/debug/test-app", size: 524_288)
        let evidence = try Fixtures.file(project + "/storage/evidence/report", size: 65_536)
        let log = try Fixtures.file(project + "/storage/logs/test.log", size: 32_768)
        try Fixtures.file(project + "/.git/objects/test", size: 16_384)
        let other = try Fixtures.file(paths.home + "/other-project/target/untouched", size: 1_048_576)
        try files.createSymbolicLink(atPath: project + "/external", withDestinationPath: parent(other))
        let originalTarget = Identity.read(target)
        let originalOther = Identity.read(other)
        let engine = Fixtures.engine(paths)
        let stored = try engine.updatePreferences(.addProjects([project, parent(parent(other)), project]))
        try check(stored.preferences.projects == [project, parent(parent(other))], "manual project registration is scoped and deduplicated")
        let ranked = try rankProjectStorage(project, home: paths.home, cancelled: { false })
        let top = ranked.filter { $0.depth == 0 }
        try check(top.map { leaf($0.path) } == ["target", "storage", ".git"] && top.allSatisfy { $0.estimate.complete },
                  "read-only ranking sorts project directories by allocated size and omits symlinks")
        let expectedEvidence = estimate(evidence, mounts: mountPoints()!, cancelled: { false }).total
        let expectedLog = estimate(log, mounts: mountPoints()!, cancelled: { false }).total
        let evidenceRow = ranked.first { $0.path == parent(evidence) }
        let measuredStorage = top.first { $0.path == project + "/storage" }?.estimate.total
        try check(evidenceRow?.depth == 1 && evidenceRow?.estimate.total == expectedEvidence
                  && measuredStorage == expectedEvidence + expectedLog,
                  "nested project breakdown is included in its parent total without recounting files")
        let privateFolder = parent(try Fixtures.file(project + "/target/private/test-only"))
        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: privateFolder)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: privateFolder) }
        let partial = try rankProjectStorage(project, home: paths.home, cancelled: { false })
        try check(partial.first?.path == project + "/target" && partial.first?.estimate.complete == false
                  && (partial.first?.estimate.total ?? 0) >= 524_288,
                  "a large readable lower bound stays ranked even when a subdirectory cannot be read")
        let removed = try engine.updatePreferences(.removeProject(project))
        try check(removed.preferences.projects == [parent(parent(other))] && Identity.read(target) == originalTarget
                  && Identity.read(other) == originalOther, "ranking and removing a project from the list leave all files intact")
        do {
            _ = try rankProjectStorage(project, home: paths.home, cancelled: { true })
            throw CleanupError("FAIL: project ranking ignored cancellation")
        } catch is CancellationError {
            print("PASS: project ranking can be cancelled")
        }
    }

    static func directoryReviewCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "local.example.directoryreview"
        _ = try Fixtures.app("Directory review", id: id, paths: paths)
        let cachePath = paths.library("Caches/" + id)
        let logPath = paths.library("Logs/" + id)
        let cacheFile = try Fixtures.file(cachePath + "/nested/original")
        try Fixtures.file(logPath + "/original")
        let unrelated = try Fixtures.file(paths.library("Application Support/" + id + "/unrelated"))
        let group = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken()).apps.first!
        let engine = Fixtures.engine(paths)
        let cacheIdentity = Identity.read(cachePath)!
        let logIdentity = Identity.read(logPath)!
        let reviews = [cachePath: DirectoryReview.capture(path: cachePath, identity: cacheIdentity),
                       logPath: DirectoryReview.capture(path: logPath, identity: logIdentity)]
        let newChild = try Fixtures.file(cachePath + "/nested/built-after-preview")
        try Data(repeating: 0x44, count: 8192).write(to: url(unrelated))
        let move = try engine.move(group: group, selected: [cachePath, logPath], estimates: [:], running: [], directoryReviews: reviews)
        var batch = try engine.state.load().batches.first { $0.id == move }!
        try check(batch.items.first { $0.id == cachePath }?.status == .skipped
                  && batch.items.first { $0.id == cachePath }?.detail.contains("重新预览") == true
                  && Identity.read(newChild) != nil, "a file added deep inside a selected directory blocks its move")
        try check(batch.items.first { $0.id == logPath }?.status == .trashed && Identity.read(unrelated) != nil,
                  "an unchanged selected directory still moves and unselected changes do not block it")
        let recheck = try engine.recheckSkipped(move, running: [])
        try check(recheck.ready.isEmpty, "normal skipped-item recheck cannot approve a changed directory without a new preview")

        let updated = DirectoryReview.capture(path: cachePath, identity: cacheIdentity)
        let original = Identity.read(cacheFile)
        try Data(repeating: 0x34, count: 8192).write(to: url(cacheFile))
        let edited = try engine.move(group: group, selected: [cachePath], estimates: [:], running: [], directoryReviews: [cachePath: updated])
        let outcome = try engine.state.load().batches.first { $0.id == edited }!.items[0]
        try check(outcome.status == .skipped && Identity.read(cacheFile) == original,
                  "in-place edits with the same path and size require a new directory preview")

        let missing = try engine.move(group: group, selected: [cachePath], estimates: [:], running: [], directoryReviews: [:])
        let missingOutcome = try engine.state.load().batches.first { $0.id == missing }!.items[0]
        try check(missingOutcome.status == .skipped && Identity.read(cachePath) != nil,
                  "directory cleanup fails closed when the preview is missing")

        let placed = batch.items.first { $0.id == logPath }!
        let destination = placed.destination!
        let destinationIdentity = placed.trashIdentity!
        let purgePreview = DirectoryReview.capture(path: destination, identity: destinationIdentity)
        try check(purgePreview.fingerprint == reviews[logPath]?.fingerprint, "moving a directory to trash preserves its content fingerprint")
        let afterMove = try Fixtures.file(destination + "/arrived-later")
        try engine.finalize(move, selected: [logPath], action: .purge, directoryReviews: [logPath: purgePreview])
        batch = try engine.state.load().batches.first { $0.id == move }!
        try check(batch.items.first { $0.id == logPath }?.status == .trashed && Identity.read(afterMove) != nil,
                  "changes after the permanent-delete preview preserve the entire trash directory")
        try engine.fixturePurge(move, selected: [logPath])
        batch = try engine.state.load().batches.first { $0.id == move }!
        try check(batch.items.first { $0.id == logPath }?.detail.contains("废纸篓里的目录内容已变化") == true
                  && Identity.read(afterMove) != nil, "a fresh purge preview cannot silently remove files added to the trash directory")
    }

    static func batchUsageCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "local.example.batchusage"
        _ = try Fixtures.app("Batch", id: id, paths: paths)
        let cache = try Fixtures.file(paths.library("Caches/" + id + "/data"))
        let log = try Fixtures.file(paths.library("Logs/" + id + "/data"))
        let settings = try Fixtures.file(paths.library("Preferences/" + id + ".plist"))
        let group = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken()).apps.first!
        let probe = BatchProbe()
        let short = Fixtures.engine(paths, clock: { probe.time }, usage: { probe.observe(); return Usage() })
        let shortID = try short.fixtureMove(group: group, selected: [parent(cache), parent(log)], estimates: [:], running: [])
        try check(probe.calls == 1 && Identity.missing(cache) && Identity.missing(log),
                  "a short move batch queries occupancy once for both items")
        try short.finalize(shortID, selected: [parent(cache), parent(log)], action: .restore)
        try check(probe.calls == 2 && Identity.read(cache) != nil && Identity.read(log) != nil,
                  "restore uses its own single batch observation")

        let longProbe = BatchProbe()
        let long = Fixtures.engine(paths, clock: { longProbe.time }, afterMove: { longProbe.advance() }) {
            longProbe.observe() == 1 ? Usage() : Usage(openFiles: [2345: [log]], programs: [2345: "/test/New Writer"])
        }
        let longID = try long.fixtureMove(group: group, selected: [parent(cache), parent(log), settings], estimates: [:], running: [])
        let outcome = try long.state.load().batches.first { $0.id == longID }!.items
        try check(longProbe.calls == 2 && outcome.filter { $0.status == .trashed }.count == 2
                  && outcome.first { $0.id == parent(log) }?.detail.contains("New Writer（PID 2345）") == true
                  && Identity.read(log) != nil,
                  "long batch refreshes before the next item and skips a newly occupied path")

        let reviewProbe = BatchProbe()
        let cleared = Fixtures.engine(paths, clock: { reviewProbe.time }, usage: { reviewProbe.observe(); return Usage() })
        let review = try cleared.recheckSkipped(longID, running: [])
        try check(reviewProbe.calls == 1 && review.ready == [parent(log)] && Identity.read(log) != nil,
                  "recheck observes once and leaves the released item in place")
        try cleared.retrySkipped(longID, selected: review.ready, running: [])
        try check(reviewProbe.calls == 2 && Identity.missing(log),
                  "confirming a retry takes a new occupancy observation")
    }

    static func expandedFeatureCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "local.example.custom"
        let standard = try Fixtures.app("Custom", id: id, paths: paths)
        let inspected = paths.home + "/Manually Selected"
        try files.createDirectory(atPath: inspected, withIntermediateDirectories: true, attributes: nil)
        let app = inspected + "/Custom.app"
        try files.moveItem(at: url(standard), to: url(app))
        let data = paths.library("Application Support/" + id)
        let work = try Fixtures.file(data + "/Workspace/keep")
        let cache = try Fixtures.file(data + "/Temporary/cache")
        let background = paths.library("LaunchAgents/" + id + ".plist")
        try Fixtures.file(background)
        try PropertyListSerialization.data(fromPropertyList: ["Label": id, "Program": app + "/Contents/MacOS/Custom"],
                                           format: .xml, options: 0).write(to: url(background))
        let engine = Fixtures.engine(paths)
        let standardOnly = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken())
        try check(standardOnly.apps.isEmpty, "custom app is absent until its location is selected")

        var journal = try engine.updatePreferences(.addLocations([app, inspected]))
        var inventory = scanInventory(paths: paths, registry: journal.registry, running: [], token: ScanToken(), preferences: journal.preferences)
        try check(inventory.apps.count == 1 && inventory.apps.first?.id == app,
                  "picked app and scan folder discover one deduplicated nonstandard installation")
        let component = inventory.components.flatMap(\.candidates).first { $0.id == background }
        try check(component?.basis.contains("Custom") == true && component?.blocked != nil,
                  "user launch agent is attributed to the app and stays read-only")

        let group = inventory.apps[0]
        let root = group.candidates.first { $0.path == data }!
        let cacheDirectory = try root.children().first { $0.path == parent(cache) }!
        let cacheFile = try cacheDirectory.children().first { $0.path == cache }!
        journal = try engine.updatePreferences(.protectPath(parent(work)))
        try check(journal.preferences.reason(for: root.path, bundles: group.bundles) != nil
                  && journal.preferences.reason(for: cacheFile.path, bundles: group.bundles) == nil,
                  "protecting a child locks its parent while leaving sibling items selectable")
        try check(journal.preferences.reason(for: root.path.uppercased(), bundles: group.bundles) != nil,
                  "case differences cannot bypass path protection")
        let blockedRoot = try engine.fixtureMove(group: group, selected: [root.id], estimates: [:], running: [])
        let rootOutcome = try engine.state.load().batches.first { $0.id == blockedRoot }!.items[0]
        try check(rootOutcome.status == .skipped && Identity.read(work) != nil, "backend blocks protected descendants after preview")

        _ = try engine.updatePreferences(.protectApp(id))
        let protectedApp = try engine.fixtureMove(group: group, selected: [cacheFile.id], estimates: [:], running: [], children: [cacheFile])
        let protectedOutcome = try engine.state.load().batches.first { $0.id == protectedApp }!.items[0]
        try check(protectedOutcome.status == .skipped && Identity.read(cache) != nil,
                  "Bundle ID protection also covers a selected nested file")
        _ = try engine.updatePreferences(.unprotectApp(id))
        let approved = try engine.fixtureMove(group: group, selected: [cacheFile.id], estimates: [:], running: [], children: [cacheFile])
        let approvedOutcome = try engine.state.load().batches.first { $0.id == approved }!.items[0]
        try check(approvedOutcome.status == .trashed && Identity.missing(cache) && Identity.read(work) != nil,
                  "explicit nested-file cleanup preserves its parent and protected workspace")
        _ = try engine.updatePreferences(.protectPath(data))
        try engine.fixturePurge(approved, selected: [cacheFile.id])
        let retained = try engine.state.load().batches.first { $0.id == approved }!.items[0]
        try check(retained.status == .trashed && retained.destination.map { Identity.read($0) != nil } == true,
                  "new protection also guards a previously trashed item from permanent deletion")

        // A newly built root does not acquire permission from the old root's preview.
        _ = try engine.updatePreferences(.unprotectPath(data))
        let replacement = try Fixtures.file(data + "/Temporary/replacement")
        let oldChild = try cacheDirectory.children().first { $0.path == replacement }!
        let movedRoot = paths.home + "/old-root"
        try files.moveItem(at: url(data), to: url(movedRoot))
        try files.createDirectory(atPath: parent(replacement), withIntermediateDirectories: true, attributes: nil)
        try files.moveItem(at: url(movedRoot + "/Temporary/replacement"), to: url(replacement))
        let stale = try engine.fixtureMove(group: group, selected: [oldChild.id], estimates: [:], running: [], children: [oldChild])
        let staleOutcome = try engine.state.load().batches.first { $0.id == stale }!.items[0]
        try check(staleOutcome.status == .skipped && Identity.read(replacement) == oldChild.identity,
                  "replacing the recognized root invalidates its previously previewed child")

        let removedID = "local.example.alreadytrashed"
        let original = try Fixtures.app("Already Removed", id: removedID, paths: paths)
        let trash = paths.home + "/.Trash/Already Removed.app"
        try files.moveItem(at: url(original), to: url(trash))
        let residue = try Fixtures.file(paths.library("Caches/" + removedID + "/data"))
        inventory = scanInventory(paths: paths, registry: journal.registry, running: [], token: ScanToken(), preferences: journal.preferences)
        let inTrash = inventory.remnants.first { $0.id == removedID }!
        try check(inTrash.name == "Already Removed" && inTrash.candidates.contains { $0.id == parent(residue) && $0.blocked == nil }
                  && Identity.read(trash) != nil, "a manually trashed bundle identifies its selectable residue and app name")
        try engine.saveObservations(inventory.registry)
        try files.removeItem(at: url(trash))
        journal = try engine.state.load()
        inventory = scanInventory(paths: paths, registry: journal.registry, running: [], token: ScanToken(), preferences: journal.preferences)
        try check(inventory.remnants.first { $0.id == removedID }?.name == "Already Removed",
                  "a verified app name remains available after emptying the trash")
    }

    private final class BatchProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var ticks: TimeInterval = 0

        var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
        var time: TimeInterval { lock.lock(); defer { lock.unlock() }; return ticks }
        @discardableResult func observe() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
        func advance() { lock.lock(); defer { lock.unlock() }; ticks += 3 }
    }

    static func inventoryCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "local.example.inventory"
        let app = try Fixtures.app("Inventory", id: id, paths: paths)
        let data = try Fixtures.file(paths.library("Caches/" + id + "/data"))
        let duplicate = try Fixtures.app("Second Copy", id: id, paths: paths)
        try Fixtures.file(paths.library("Preferences/local.unknown.app.plist"))
        try Fixtures.file(paths.library("Logs/local.unknown.app/entry"))
        var snapshot = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken())
        let duplicateGroup = snapshot.apps.first { $0.id == app }!
        try check(duplicateGroup.candidates.first { $0.id == parent(data) }?.blocked != nil, "another installed copy locks shared data")
        let unknown = snapshot.remnants.first { $0.id == "local.unknown.app" }
        try check(unknown?.candidates.allSatisfy { $0.blocked == nil } == true, "multiple exact paths identify selectable residue")
        try Fixtures.file(paths.library("Preferences/local.example.sharedhelper.plist"))
        try Fixtures.file(paths.library("Caches/local.example.sharedhelper/data"))
        snapshot = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken())
        try check(!snapshot.remnants.contains { $0.id == "local.example.sharedhelper" },
                  "unknown helpers sharing an installed vendor are not presented as residue")
        try files.removeItem(at: url(duplicate))
        let live = Running(bundle: id, path: app, executable: app + "/Contents/MacOS/Inventory", pid: 1742, name: "Inventory")
        snapshot = scanInventory(paths: paths, registry: Registry(), running: [live], token: ScanToken())
        try check(snapshot.apps.first?.candidates.allSatisfy { $0.blocked?.contains("Inventory（PID 1742）") == true } == true,
                  "running application is locked and identifies its process")

        let external = AppEntry(path: paths.home + "/Offline/Inventory.app", name: "Inventory", bundle: id,
                                version: "1.0", protected: false, identity: snapshot.apps[0].app!.identity)
        var registry = snapshot.registry
        registry.observe(external)
        try files.removeItem(at: url(app))
        snapshot = scanInventory(paths: paths, registry: registry, running: [], token: ScanToken())
        let offline = snapshot.remnants.first { $0.id == id }
        try check(offline == nil, "unavailable historical installation does not appear as selectable residue")

        try Fixtures.file(paths.library("Application Support/Postman/entry"))
        snapshot = scanInventory(paths: paths, registry: registry, running: [], token: ScanToken())
        let postman = snapshot.remnants.first { $0.id == "com.postmanlabs.mac" }!
        try check(postman.name == "Postman" && postman.candidates.allSatisfy { $0.blocked == nil },
                  "exact catalog residue is selectable and shows its app name")
        try check(Identity.read(data) != nil, "inventory is read-only for application data")
    }

    static func sizeCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let root = paths.home + "/large-directory"
        let first = try Fixtures.file(root + "/nested/cache", size: 131_072)
        let second = try Fixtures.file(root + "/nested/more/output", size: 262_144)
        let external = try Fixtures.file(paths.home + "/outside", size: 1_048_576)
        try files.linkItem(at: url(first), to: url(root + "/hard-link"))
        try files.createSymbolicLink(atPath: root + "/symbolic-link", withDestinationPath: external)
        let mounts = mountPoints()!
        let fast = estimate(root, mounts: mounts, cancelled: { false }, seconds: 0)
        let full = estimate(root, mounts: mounts, cancelled: { false }, seconds: nil)
        let expected = [first, second].map { estimate($0, mounts: mounts, cancelled: { false }).total }.reduce(0, +)
        try check(!fast.complete && full.complete && full.total == expected && full.total >= 393_216,
                  "complete traversal bypasses the quick budget and deduplicates hard links (quick \(fast.label), full \(full.label), expected \(expected) bytes)")
        var calls = 0
        let cancelled = estimate(root, mounts: mounts, cancelled: { calls += 1; return calls >= 3 }, seconds: nil)
        try check(!cancelled.complete && Identity.read(first) != nil && Identity.read(external) != nil,
                  "complete traversal can be cancelled without changing files")
    }

    static func cleanupCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let bundle = "local.example.cleanup"
        let app = try Fixtures.app("Cleanup", id: bundle, paths: paths)
        let first = try Fixtures.file(paths.library("Caches/" + bundle + "/cache"))
        let second = try Fixtures.file(paths.library("Logs/" + bundle + "/log"))
        let third = try Fixtures.file(paths.library("Preferences/" + bundle + ".plist"))
        let unrelated = try Fixtures.file(paths.home + "/.Trash/unrelated")
        let group = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken()).apps.first!

        let background = Fixtures.engine(paths, usage: {
            Usage(programs: [1701: "/test/Background Service"], services: [1701: [bundle + ".background"]])
        })
        let backgroundBatch = try background.fixtureMove(group: group, selected: [app, parent(first)], estimates: [:], running: [])
        let backgroundItems = try background.state.load().batches.first { $0.id == backgroundBatch }!.items
        try check(Identity.read(app) != nil && Identity.read(first) != nil
                  && backgroundItems.allSatisfy { $0.detail.contains("Background Service（PID 1701）") },
                  "active launchd service blocks application and data with name and PID")
        let openFile = Fixtures.engine(paths, usage: { Usage(openFiles: [1702: [first]], commandNames: [1702: "writer"]) })
        let openBatch = try openFile.fixtureMove(group: group, selected: [parent(first)], estimates: [:], running: [])
        let openDetail = try openFile.state.load().batches.first { $0.id == openBatch }!.items[0].detail
        try check(Identity.read(first) != nil && openDetail.contains("writer（PID 1702）"),
                  "open child file protects its candidate folder with name and PID")

        try files.moveItem(at: url(third), to: url(paths.home + "/untouched-original"))
        try Fixtures.file(third)
        let engine = Fixtures.engine(paths)
        _ = try engine.fixtureMove(group: group, selected: [third], estimates: [:], running: [])
        try check(Identity.read(third) != nil, "file replaced after preview is skipped")

        let move = try engine.fixtureMove(group: group, selected: [app, parent(first), parent(second)], estimates: [:], running: [])
        var batch = try engine.state.load().batches.first { $0.id == move }!
        try check(batch.items.count == 3 && batch.items.allSatisfy { $0.status == .trashed && $0.destination != nil },
                  "app bundle and selected related files move to trash and are journaled")
        let secondTrash = batch.items.first { $0.id == parent(second) }!.destination!
        let appTrash = batch.items.first { $0.id == app }!.destination!
        try engine.fixturePurge(move, selected: [parent(first)])
        batch = try engine.state.load().batches.first { $0.id == move }!
        try check(batch.items.first { $0.id == parent(first) }?.status == .deleted
                  && Identity.read(secondTrash) != nil && Identity.read(appTrash) != nil && Identity.read(unrelated) != nil,
                  "per-item permanent deletion leaves unrelated and unselected items alone")
        try check(batch.availableBefore != nil && batch.availableAfter != nil,
                  "permanent deletion records fresh volume readings before and after")

        try Fixtures.file(second)
        try engine.finalize(move, selected: [parent(second)], action: .restore)
        batch = try engine.state.load().batches.first { $0.id == move }!
        try check(batch.items.first { $0.id == parent(second) }?.status == .trashed
                  && Identity.read(second) != nil && Identity.read(secondTrash) != nil,
                  "restore conflict keeps both copies")
        try files.removeItem(at: url(parent(second)))
        try engine.finalize(move, selected: [parent(second)], action: .restore)
        batch = try engine.state.load().batches.first { $0.id == move }!
        try check(batch.items.first { $0.id == parent(second) }?.status == .restored && Identity.read(second) != nil,
                  "restore returns the original test data without overwrite")

        try files.moveItem(at: url(appTrash), to: url(paths.home + "/retained-app"))
        try Fixtures.file(appTrash)
        try engine.fixturePurge(move, selected: [app])
        batch = try engine.state.load().batches.first { $0.id == move }!
        try check(batch.items.first { $0.id == app }?.status == .review && Identity.read(appTrash) != nil,
                  "trash entry replaced after the move is never permanently deleted")
    }

    static func recheckCases() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "local.example.recheck"
        let app = try Fixtures.app("Recheck", id: id, paths: paths)
        let cache = try Fixtures.file(paths.library("Caches/" + id + "/in-use"))
        let log = try Fixtures.file(paths.library("Logs/" + id + "/in-use"))
        let preference = try Fixtures.file(paths.library("Preferences/" + id + ".plist"))
        let pending = try Fixtures.file(paths.library("Application Support/" + id + "/untouched"))
        let group = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken()).apps.first!
        let engine = Fixtures.engine(paths)

        let usage = Usage.parse(openFiles: "p1801\0cfirst writer\0\nn\(cache)\0\np1802\0csecond writer\0\nn\(log)\0",
                                programs: "   1801 /test/First Writer\n   1802 /test/Second Writer\n",
                                services: "PID\tStatus\tLabel\n-\t0\t\(id).stopped\n")
        try check(usage.openFiles[1801] == [cache] && usage.openFiles[1802] == [log] && usage.services.isEmpty,
                  "process observation keeps file paths paired with the correct PID")
        let handle = try FileHandle(forReadingFrom: url(cache))
        let native = try Usage.live()
        try handle.close()
        try check(native.openFiles[Int(getpid())]?.contains(cache) == true,
                  "native lsof reports the PID of an actual open temporary file")

        let occupied = Fixtures.engine(paths, usage: { usage })
        let batchID = try occupied.fixtureMove(group: group, selected: [parent(cache), parent(log), preference], estimates: [:], running: [])
        var journal = try engine.state.load()
        let finished = journal.batches[0].items.first { $0.id == preference }!
        let pendingCandidate = group.candidates.first { $0.id == parent(pending) }!
        journal.batches[0].items.append(Change(candidate: pendingCandidate, estimatedBytes: nil))
        try engine.state.save(journal)

        let logBusy = Fixtures.engine(paths, usage: {
            Usage(openFiles: [1802: [log]], programs: [1802: "/test/Second Writer"])
        })
        let review = try logBusy.recheckSkipped(batchID, running: [])
        try check(review.ready == [parent(cache)] && Identity.read(cache) != nil && Identity.read(log) != nil,
                  "recheck finds the released item without moving anything")
        let restarted = Fixtures.engine(paths, usage: {
            Usage(openFiles: [1803: [cache]], programs: [1803: "/test/Restarted Writer"])
        })
        try restarted.retrySkipped(batchID, selected: review.ready, running: [])
        let retry = try engine.state.load().batches[0]
        try check(retry.items.first { $0.id == parent(cache) }?.detail.contains("Restarted Writer（PID 1803）") == true
                  && Identity.read(cache) != nil,
                  "cleanup rechecks occupancy after confirmation and preserves a reoccupied item")
        let cleared = try logBusy.recheckSkipped(batchID, running: [])
        try logBusy.retrySkipped(batchID, selected: cleared.ready, running: [])
        let completed = try engine.state.load().batches[0]
        try check(completed.items.first { $0.id == parent(cache) }?.status == .trashed
                  && completed.items.first { $0.id == parent(log) }?.status == .skipped
                  && completed.items.first { $0.id == parent(pending) }?.status == .pending
                  && completed.items.first { $0.id == preference }?.destination == finished.destination
                  && Identity.read(log) != nil && Identity.read(pending) != nil,
                  "confirmed retry acts only on the reviewed skipped item")

        let appBusy = Fixtures.engine(paths, usage: { Usage(services: [1804: [id + ".background"]]) })
        let uninstall = try appBusy.fixtureMove(group: group, selected: [app, parent(log)], estimates: [:], running: [])
        let appReview = try engine.recheckSkipped(uninstall, running: [])
        try check(appReview.ready == [app, parent(log)], "recheck respects the app-first cleanup order")
        try engine.retrySkipped(uninstall, selected: [parent(log)], running: [])
        try check(Identity.read(log) != nil && Identity.read(app) != nil,
                  "retrying related data alone cannot bypass a skipped uninstall")
        try engine.retrySkipped(uninstall, selected: appReview.ready, running: [])
        try check(Identity.missing(app) && Identity.missing(log), "confirmed retry moves the app before its related data")
    }

    static func interruptionCase() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let id = "local.example.interruption"
        _ = try Fixtures.app("Interrupted", id: id, paths: paths)
        try Fixtures.file(paths.library("Caches/" + id + "/cache"))
        try Fixtures.file(paths.library("Logs/" + id + "/log"))
        let partial = scanInventory(paths: paths, registry: Registry(), running: [], token: ScanToken())
        let group = partial.apps.first!
        let engine = Fixtures.engine(paths)
        let cache = group.candidates.first { $0.kind == .cache }!
        let log = group.candidates.first { $0.kind == .log }!
        let cacheReview = DirectoryReview.capture(path: cache.path, identity: cache.identity)
        try files.moveItem(at: url(log.path), to: url(paths.home + "/.Trash/unknown-destination"))
        let batch = Batch(groupID: group.id, name: group.name, appPath: group.app?.path,
                          bundles: group.bundles, helpers: group.helpers,
                          items: [Change(candidate: cache, estimatedBytes: nil, status: .moving, directoryReview: cacheReview),
                                  Change(candidate: log, estimatedBytes: nil, status: .moving)])
        try engine.state.save(Journal(registry: partial.registry, batches: [batch]))
        var actual = try engine.reconcile().batches[0]
        try check(actual.items[0].status == .pending && actual.items[1].status == .review,
                  "interrupted move distinguishes safe retry from unknown destination")
        try engine.resume(batch.id, running: [])
        actual = try engine.state.load().batches[0]
        try check(actual.items[0].status == .trashed && actual.items[1].status == .review,
                  "resume only acts on pending items and leaves unknown state untouched")
    }

    static func nativeTrashCase() throws {
        let paths = try Fixtures.root()
        defer { try? files.removeItem(at: url(paths.home)) }
        let testPath = try Fixtures.file(paths.home + "/AppCleanup-Native-Trash-Test-" + UUID().uuidString)
        let initial = Identity.read(testPath)!
        var returned: NSURL?
        try files.trashItem(at: url(testPath), resultingItemURL: &returned)
        guard let returned = returned as URL?, let actual = Identity.read(returned.path), actual == initial,
              leaf(returned.path).hasPrefix("AppCleanup-Native-Trash-Test-"),
              parent(returned.path) == Paths.live.home + "/.Trash" else {
            throw CleanupError("Native trash did not return the expected test path and file identity")
        }
        try files.removeItem(at: returned)
        try check(Identity.missing(testPath) && Identity.missing(returned.path), "macOS native trash API preserved the temporary item identity")

        let folder = paths.home + "/AppCleanup-Native-Trash-Test-" + UUID().uuidString
        try Fixtures.file(folder + "/nested/entry")
        let identity = Identity.read(folder)!
        let review = DirectoryReview.capture(path: folder, identity: identity)
        var trashedFolder: NSURL?
        try files.trashItem(at: url(folder), resultingItemURL: &trashedFolder)
        guard let destination = trashedFolder as URL?, Identity.read(destination.path) == identity,
              parent(destination.path) == Paths.live.home + "/.Trash" else {
            throw CleanupError("Native trash did not return the expected temporary directory")
        }
        defer { try? files.removeItem(at: destination) }
        _ = try DirectoryReview.verify(review, path: destination.path, identity: identity)
        try check(Identity.missing(folder), "native trash preserves the directory fingerprint across relocation")
    }
}

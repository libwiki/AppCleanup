import AppKit
import Darwin
import Foundation

private struct LibraryRule {
    let folder: String
    let suffix: String
    let kind: Kind
}

private let libraryRules = [
    LibraryRule(folder: "Application Support", suffix: "", kind: .data),
    LibraryRule(folder: "Caches", suffix: "", kind: .cache),
    LibraryRule(folder: "Caches", suffix: ".shipit", kind: .cache),
    LibraryRule(folder: "Logs", suffix: "", kind: .log),
    LibraryRule(folder: "Preferences", suffix: ".plist", kind: .settings),
    LibraryRule(folder: "Preferences/ByHost", suffix: ".plist", kind: .settings),
    LibraryRule(folder: "HTTPStorages", suffix: "", kind: .data),
    LibraryRule(folder: "HTTPStorages", suffix: ".binarycookies", kind: .data),
    LibraryRule(folder: "Cookies", suffix: ".binarycookies", kind: .data),
    LibraryRule(folder: "Saved Application State", suffix: ".savedstate", kind: .data),
    LibraryRule(folder: "Containers", suffix: "", kind: .container),
    LibraryRule(folder: "Application Scripts", suffix: "", kind: .container),
    LibraryRule(folder: "WebKit", suffix: "", kind: .data)
]

private struct IndexedFile {
    let path: String
    let kind: Kind
}

struct AppIndex {
    let paths: Paths
    var incomplete: [String] = []

    func readApplication(_ path: String, protect: Bool = false) -> AppEntry? {
        guard path.lowercased().hasSuffix(".app"), canonicalLocation(path),
              let identity = Identity.read(path), identity.isDirectory,
              let bundle = Bundle(url: url(path)), let originalID = bundle.bundleIdentifier,
              case let id = originalID.lowercased(),
              !id.isEmpty else { return nil }
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? (leaf(path) as NSString).deletingPathExtension
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let componentPaths = ["Contents/Library/SystemExtensions", "Contents/Library/LaunchServices", "Contents/Library/LoginItems",
                              "Contents/Library/PrivilegedHelperTools", "Contents/Library/Uninstall.app"]
        let protected = protect || id == productID || id == "local.appcleanuptool.preview" || id == "com.apple.dt.xcode"
        let executable = bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String
        return AppEntry(path: path, name: name, bundle: id, version: version, protected: protected,
                        identity: identity, executable: executable,
                        hasBundledComponents: componentPaths.contains { Identity.read(path + "/" + $0) != nil },
                        bundleIdentifiers: [originalID] + bundledIdentifiers(path))
    }

    private func bundledIdentifiers(_ path: String) -> [String] {
        let folders = ["Library/LoginItems", "Library/LaunchServices", "Library/PrivilegedHelperTools",
                       "Library/SystemExtensions", "XPCServices", "PlugIns", "Helpers", "Frameworks"]
        let extensions = Set(["app", "appex", "xpc", "systemextension"])
        return folders.flatMap { relative -> [String] in
            let directory = path + "/Contents/" + relative
            guard canonicalLocation(directory), let names = try? files.contentsOfDirectory(atPath: directory) else { return [] }
            return names.compactMap { name in
                guard extensions.contains((name as NSString).pathExtension.lowercased()) else { return nil }
                let component = directory + "/" + name
                guard canonicalLocation(component), let id = Bundle(url: url(component))?.bundleIdentifier,
                      validBundleID(id.lowercased()), !id.lowercased().hasPrefix("com.apple.") else { return nil }
                return id
            }
        }
    }

    mutating func apps(token: ScanToken = ScanToken(), locations: [ScanLocation] = []) -> [AppEntry] {
        var result: [AppEntry] = []
        for folder in paths.appRoots + paths.systemRoots {
            collect(folder, depth: 0, protect: paths.systemRoots.contains(folder), token: token, result: &result)
        }
        let homeDevice = Identity.read(paths.home)?.device
        for location in locations where !token.cancelled {
            guard ScanLocation.permitted(location.path, paths: paths),
                  let device = Identity.read(location.path)?.device else {
                if !location.isApplication { incomplete.append(location.path) }
                continue
            }
            let protect = inside(location.path, "/Volumes") || device != homeDevice
            if location.isApplication {
                if let entry = readApplication(location.path, protect: protect) { result.append(entry) }
            } else {
                collect(location.path, depth: 0, protect: protect, token: token, result: &result)
            }
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.path).inserted }
    }

    private mutating func collect(_ folder: String, depth: Int, protect: Bool,
                                  token: ScanToken, result: inout [AppEntry]) {
        guard depth <= 3, !token.cancelled, canonicalLocation(folder),
              Identity.read(folder)?.isDirectory == true else { return }
        let entries: [String]
        do { entries = try files.contentsOfDirectory(atPath: folder) }
        catch { incomplete.append(folder); return }
        for name in entries where !name.hasPrefix(".") && !token.cancelled {
            let path = folder + "/" + name
            if name.lowercased().hasSuffix(".app") {
                if let app = readApplication(path, protect: protect) { result.append(app) }
            } else if (name as NSString).pathExtension.isEmpty {
                collect(path, depth: depth + 1, protect: protect, token: token, result: &result)
            }
        }
    }

    func linkedCopies(_ ids: [String], known: [AppEntry]) -> [AppEntry] {
        var result = known.filter { ids.contains($0.bundle) }
        if paths.inspectHost {
            for id in ids {
                if let location = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
                   !inside(location.resolvingSymlinksInPath().path, paths.home + "/.Trash"),
                   let entry = readApplication(location.resolvingSymlinksInPath().path),
                   ids.contains(entry.bundle), !result.contains(where: { $0.path == entry.path }) {
                    result.append(entry)
                }
            }
        }
        return result
    }

    func hasUnavailableLocation(_ ids: [String], registry: Registry) -> Bool {
        ids.flatMap { registry.apps[$0]?.locations ?? [] }.contains { entry in
            if Identity.read(entry.path) != nil { return false }
            return !Identity.missing(entry.path)
                || Identity.read(parent(entry.path))?.device != entry.identity.device
                || !canonicalLocation(parent(entry.path))
        }
    }

    func knownCopies(_ ids: [String], registry: Registry) -> [AppEntry] {
        ids.flatMap { registry.apps[$0]?.locations ?? [] }.compactMap { readApplication($0.path) }
            .filter { ids.contains($0.bundle) }
    }
}

func knownFamily(_ id: String) -> Family? { Family.all.first { $0.bundles.contains(id) } }

func createCandidate(_ path: String, kind: Kind, basis: String, blocked: String? = nil) -> Candidate? {
    guard let identity = Identity.read(path) else { return nil }
    let protection = blocked ?? (!canonicalLocation(path) || identity.isLink ? "路径包含符号链接" : nil)
    return Candidate(path: path, kind: kind, basis: basis, identity: identity, blocked: protection,
                     modifiedAt: modificationDate(path))
}

private func modificationDate(_ path: String) -> Date? {
    try? url(path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
}

private func prettyOrder(_ candidates: [Candidate]) -> [Candidate] {
    let order: [Kind] = [.app, .cache, .log, .settings, .data, .container, .system]
    return candidates.sorted {
        let left = order.firstIndex(of: $0.kind) ?? order.count
        let right = order.firstIndex(of: $1.kind) ?? order.count
        if left == right { return $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return left < right
    }
}

private func activeReason(ids: [String], appPath: String? = nil, running: [Running]) -> String? {
    let matches = running.filter { process in
        ids.contains(where: { process.bundle == $0 || process.bundle.hasPrefix($0 + ".") })
        || (appPath.map { inside(process.path, $0) || inside(process.executable, $0) } ?? false)
    }
    guard !matches.isEmpty else { return nil }
    let labels = matches.map(\.label).filter { !$0.isEmpty }
    return labels.isEmpty ? "应用或辅助进程正在运行" : "应用或辅助进程正在运行 · " + labels.joined(separator: "、")
}

func scanInventory(paths: Paths, registry previous: Registry, running: [Running], token: ScanToken,
                   onlyBundles: Set<String>? = nil, preferences: CleanupPreferences = CleanupPreferences()) -> Inventory {
    var index = AppIndex(paths: paths)
    let all = index.apps(token: token, locations: preferences.scanLocations)
    var registry = previous
    let hidden = Set([productID, "local.appcleanuptool.preview"])
    let trash = paths.home + "/.Trash"
    if canonicalLocation(trash), let names = try? files.contentsOfDirectory(atPath: trash) {
        for name in names where !token.cancelled && name.lowercased().hasSuffix(".app") {
            let location = trash + "/" + name
            if let onlyBundles, let id = Bundle(url: url(location))?.bundleIdentifier?.lowercased(),
               !onlyBundles.contains(id) { continue }
            if let app = index.readApplication(location), !hidden.contains(app.bundle) {
                registry.observeTrash(app)
            }
        }
    }
    let local = all.filter { app in
        !hidden.contains(app.bundle) && (onlyBundles?.contains(app.bundle) ?? true)
            && (paths.appRoots.contains { inside(app.path, $0) }
                || preferences.scanLocations.contains { location in
                    location.isApplication ? app.path == location.path : inside(app.path, location.path)
                })
    }
    for app in local { registry.observe(app) }
    var owners: [String: Set<String>] = [:]
    for app in all {
        for id in app.bundleIdentifiers ?? [app.bundle] { owners[id.lowercased(), default: []].insert(app.path) }
    }
    var inventory = Inventory(apps: [], remnants: [], developer: [], registry: registry, incomplete: index.incomplete)
    var entries: [String: [IndexedFile]] = [:]
    var cache: [String: [String]] = [:]
    for rule in libraryRules where !token.cancelled {
        let directory = paths.library(rule.folder)
        guard canonicalLocation(directory), Identity.read(directory)?.isDirectory == true else { continue }
        let children: [String]
        if let indexed = cache[directory] {
            children = indexed
        } else {
            do { children = try files.contentsOfDirectory(atPath: directory); cache[directory] = children }
            catch { inventory.incomplete.append(directory); continue }
        }
        for name in children {
            let lower = name.lowercased()
            guard lower.hasSuffix(rule.suffix) else { continue }
            var id = String(lower.dropLast(rule.suffix.count))
            if rule.folder == "Preferences/ByHost", let dot = id.lastIndex(of: ".") {
                guard UUID(uuidString: String(id[id.index(after: dot)...])) != nil else { continue }
                id = String(id[..<dot])
            }
            guard validBundleID(id), onlyBundles?.contains(id) ?? true else { continue }
            entries[id, default: []].append(IndexedFile(path: directory + "/" + name, kind: rule.kind))
        }
    }

    func candidates(_ ids: [String], family: Family?, appPaths: [String] = [], blocked: String? = nil) -> [Candidate] {
        var used = Set<String>()
        var matches: [Candidate] = []
        let extra = family?.paths ?? []
        for (path, kind) in extra {
            let actual = paths.library(path)
            if let candidate = createCandidate(actual, kind: kind, basis: "已核实的应用专用路径", blocked: blocked) {
                matches.append(candidate); used.insert(actual.lowercased())
            }
        }
        for id in ids {
            for file in entries[id] ?? [] where used.insert(file.path.lowercased()).inserted {
                if let match = createCandidate(file.path, kind: file.kind, basis: "匹配 Bundle ID · " + id, blocked: blocked) {
                    matches.append(match)
                }
            }
        }
        if !appPaths.isEmpty {
            let agents = paths.library("LaunchAgents")
            if canonicalLocation(agents), let names = try? files.contentsOfDirectory(atPath: agents) {
                for name in names where name.hasSuffix(".plist") {
                    let path = agents + "/" + name
                    guard let candidate = createCandidate(path, kind: .settings, basis: "应用专用的登录启动配置", blocked: blocked),
                          candidate.identity.kind == UInt16(S_IFREG), canonicalLocation(path),
                          let size = try? url(path).resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1_048_576,
                          let data = try? Data(contentsOf: url(path)),
                          let plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
                          let label = (plist["Label"] as? String)?.lowercased(), ids.contains(label),
                          let program = (plist["Program"] as? String) ?? (plist["ProgramArguments"] as? [String])?.first,
                          program.hasPrefix("/"), url(program).standardizedFileURL.path == program,
                          appPaths.contains(where: { inside(program, $0 + "/Contents") }) else { continue }
                    matches.append(candidate)
                }
            }
        }
        return prettyOrder(matches)
    }

    for app in local where !token.cancelled {
        let family = knownFamily(app.bundle)
        let familyIDs = family?.bundles ?? [app.bundle]
        let ownIdentifiers = (app.bundleIdentifiers ?? [app.bundle]).filter { id in
            (owners[id.lowercased()] ?? []).subtracting([app.path]).isEmpty
        }
        let ids = Array(Set(familyIDs + ownIdentifiers.map { $0.lowercased() })).sorted()
        let copies = index.linkedCopies(familyIDs, known: all + index.knownCopies(familyIDs, registry: registry))
        let shared = copies.contains { !inside($0.path, app.path) }
        let protected = app.protected ? "系统应用、工具自身或受保护位置，仅供查看" : nil
        var group = Group(id: app.path, name: app.name,
                          subtitle: app.version.isEmpty ? app.bundle : app.version + " · " + app.bundle,
                          app: app, bundles: ids, helpers: family?.helpers ?? [],
                          candidates: [], review: nil)
        let activity = activeReason(ids: ids, appPath: app.path, running: running)
        let reason = protected ?? activity
        let appCandidate = Candidate(path: app.path, kind: .app, basis: "已安装的应用包", identity: app.identity,
                                     blocked: reason, modifiedAt: modificationDate(app.path))
        let sharedReason = shared ? "仍有其他安装副本，数据可能共享" : !index.incomplete.isEmpty
            ? "部分安装目录未能核对" : nil
        var matches = candidates(ids, family: family, appPaths: [app.path], blocked: reason ?? sharedReason)
        let byName = paths.library("Application Support/" + leaf(app.name))
        if !matches.contains(where: { $0.path.caseInsensitiveCompare(byName) == .orderedSame }),
           let match = createCandidate(byName, kind: .data, basis: "仅名称相同", blocked: "目录归属需要核对") {
            matches.append(match)
        }
        group = Group(id: group.id, name: group.name, subtitle: group.subtitle, app: app, bundles: ids,
                      helpers: group.helpers + [app.executable].compactMap { $0 },
                      candidates: [appCandidate] + prettyOrder(matches),
                      review: reason ?? sharedReason, currentlyRunning: activity != nil,
                      privacyIdentifiers: shared ? [] : ownIdentifiers)
        inventory.apps.append(group)
    }

    let installed = Set(owners.keys).union(running.map(\.bundle))
    func relatedBundle(_ bundle: String, to id: String) -> Bool {
        bundle == id || id.hasPrefix(bundle + ".") || bundle.hasPrefix(id + ".")
    }

    @discardableResult func appendRemnant(_ ids: [String], family: Family?, name: String?) -> Bool {
        let helperPath = family?.residueHelper.map { paths.library($0.path) }
        let helperID = family?.residueHelper?.bundle
        let primaryIDs = ids.filter { $0 != helperID }
        guard let id = ids.first, index.incomplete.isEmpty,
              !owners.keys.contains(where: { bundle in primaryIDs.contains { relatedBundle(bundle, to: $0) } }),
              !index.hasUnavailableLocation(ids, registry: registry) else { return false }
        if let helperPath, let helperID {
            let copies = index.linkedCopies([helperID], known: all + index.knownCopies([helperID], registry: registry))
            guard copies.allSatisfy({ $0.path == helperPath }), (owners[helperID] ?? []).subtracting([helperPath]).isEmpty,
                  !running.contains(where: { $0.bundle == helperID && !inside($0.executable, helperPath) }) else { return false }
        }
        let helper = helperPath.flatMap { index.readApplication($0) }.flatMap { $0.bundle == helperID ? $0 : nil }
        let previousPaths = ids.flatMap { registry.apps[$0]?.locations.map(\.path) ?? [] }
        var matches = candidates(ids, family: family, appPaths: previousPaths).filter {
            $0.blocked == nil && preferences.reason(for: $0.path, bundles: ids) == nil
        }
        guard !matches.isEmpty else { return false }
        func isInsideResidue(_ path: String) -> Bool {
            let location = comparableLocalPath(path)
            return matches.contains { $0.identity.isDirectory && inside(location, comparableLocalPath($0.path)) }
        }
        let copies = index.linkedCopies(primaryIDs, known: all + index.knownCopies(primaryIDs, registry: registry))
        let related = running.filter { process in primaryIDs.contains { relatedBundle(process.bundle, to: $0) } }
        guard copies.allSatisfy({ isInsideResidue($0.path) }),
              related.allSatisfy({ isInsideResidue($0.path) && isInsideResidue($0.executable) }) else { return false }
        let activity = activeReason(ids: ids, appPath: helperPath, running: running)
        if let activity {
            for index in matches.indices { matches[index].blocked = activity }
        }
        let subtitle = (activity != nil ? "后台程序正在运行" : name == nil ? "应用名称未识别" : "可清理") + " · " + id
        let knownIdentifiers = ids.flatMap { key -> [String] in
            let seen = registry.apps[key]
            return ((seen?.locations ?? []) + [seen?.trashLocation].compactMap { $0 })
                .flatMap { $0.bundleIdentifiers ?? [] }
        }.filter { ids.contains($0.lowercased()) }
        inventory.remnants.append(Group(id: id, name: name ?? id, subtitle: subtitle, app: nil,
                                        bundles: ids, helpers: family?.helpers ?? [], candidates: matches, review: activity,
                                        currentlyRunning: activity != nil, privacyIdentifiers: knownIdentifiers,
                                        residueHelper: helper))
        return true
    }

    var seenIDs = Set<String>()
    seenIDs.formUnion(Family.all.compactMap { $0.residueHelper?.bundle })
    let knownIDs = Set(registry.apps.keys).union(Family.all.flatMap(\.bundles))
    for id in (onlyBundles.map { knownIDs.intersection($0) } ?? knownIDs).sorted()
        where !seenIDs.contains(id) && !token.cancelled && !hidden.contains(id) {
        guard !id.hasPrefix("com.apple.") else { continue }
        let family = knownFamily(id)
        let mainIDs = family?.bundles ?? [id]
        let observed = mainIDs.compactMap { registry.apps[$0] }.first { !$0.locations.isEmpty || $0.seenInTrash == true }
        guard family != nil || observed != nil else { continue }
        let components = mainIDs.flatMap { key -> [String] in
            let seen = registry.apps[key]
            return ((seen?.locations ?? []) + [seen?.trashLocation].compactMap { $0 })
                .flatMap { $0.bundleIdentifiers ?? [] }.map { $0.lowercased() }
                .filter { owners[$0]?.isEmpty != false }
        }
        let relatedIDs = components + [family?.residueHelper?.bundle].compactMap { $0 }
        let ids = mainIDs + Set(relatedIDs).subtracting(mainIDs).sorted()
        seenIDs.formUnion(ids)
        appendRemnant(ids, family: family, name: observed?.lastName ?? observed?.locations.last?.name ?? family?.name)
    }

    let installedVendors = Set(installed.map { $0.split(separator: ".").prefix(2).joined(separator: ".") })
    for id in entries.keys.sorted() where !token.cancelled && !seenIDs.contains(id) {
        guard !id.hasPrefix("com.apple."), !id.hasPrefix("group."), !id.hasPrefix("systemgroup."),
              id != productID, id != "local.appcleanuptool.preview", let entries = entries[id],
              registry.apps[id]?.verifiedResidue == true || Set(entries.map { parent($0.path) }).count >= 2 else { continue }
        // Similar bundle IDs from an installed vendor can be shared helper components.
        let vendor = id.split(separator: ".").prefix(2).joined(separator: ".")
        guard !installedVendors.contains(vendor) else { continue }
        if appendRemnant([id], family: nil, name: nil) {
            var seen = registry.apps[id] ?? SeenApp(locations: [])
            seen.verifiedResidue = true
            registry.apps[id] = seen
        }
    }

    if paths.inspectHost && onlyBundles == nil {
        let categories: [(String, [(String, String)])] = [
            ("Xcode 与工具链", [("/Applications/Xcode.app", "Xcode 应用"),
                             (paths.library("Developer/Xcode"), "Xcode 用户资料"),
                             ("/Library/Developer/CommandLineTools", "Command Line Tools · 受保护")]),
            ("iOS 模拟器", [(paths.library("Developer/CoreSimulator/Devices"), "模拟器设备"),
                        ("/Library/Developer/CoreSimulator/Caches", "系统模拟器缓存"),
                        ("/Library/Developer/CoreSimulator/Images", "运行时登记"),
                        ("/System/Library/AssetsV2/com_apple_MobileAsset_iOSSimulatorRuntime", "系统运行时资源")]
                       + (mountPoints() ?? []).filter { $0.contains("/CoreSimulator/Volumes/") }.map { ($0, "已挂载运行时") })
        ]
        inventory.developer = categories.map { name, rows in
            let matches = rows.compactMap { path, label in
                createCandidate(path, kind: .system, basis: label, blocked: "开发资源只读")
            }
            return Group(id: name, name: name, subtitle: "只读 · \(matches.count) 个位置", app: nil,
                         bundles: [], helpers: [], candidates: matches, review: nil)
        }
    }
    if onlyBundles == nil && !token.cancelled {
        inventory.components = componentGroups(paths: paths, applications: local, token: token)
    }
    inventory.apps.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    inventory.remnants.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    inventory.registry = registry
    return inventory
}

private func componentGroups(paths: Paths, applications: [AppEntry], token: ScanToken) -> [Group] {
    var categories: [(String, [(String, String)])] = [
        ("启动项与后台服务", [(paths.library("LaunchAgents"), "用户 LaunchAgent")]),
        ("扩展与附加组件", [(paths.library("PreferencePanes"), "偏好面板"),
                       (paths.library("Screen Savers"), "屏幕保护程序"),
                       (paths.library("Safari/Extensions"), "Safari 扩展")])
    ]
    if paths.inspectHost {
        categories[0].1 += [("/Library/LaunchAgents", "系统级 LaunchAgent"), ("/Library/LaunchDaemons", "系统级 LaunchDaemon")]
        categories[1].1 += [("/Library/PreferencePanes", "系统级偏好面板"),
                             ("/Library/Screen Savers", "系统级屏幕保护程序"),
                             ("/Library/QuickLook", "快速查看插件")]
    }
    let bundles = Dictionary(grouping: applications, by: \.bundle)
    var groups = categories.map { name, locations in
        var candidates: [Candidate] = []
        for (folder, kind) in locations where !token.cancelled {
            guard canonicalLocation(folder), let entries = try? files.contentsOfDirectory(atPath: folder) else { continue }
            for entry in entries.sorted() where !entry.hasPrefix(".") && !token.cancelled {
                let path = folder + "/" + entry
                var detail = kind + " · " + entry
                if folder.hasSuffix("LaunchAgents") || folder.hasSuffix("LaunchDaemons") {
                    guard entry.hasSuffix(".plist") else { continue }
                    if canonicalLocation(path), let size = try? url(path).resourceValues(forKeys: [.fileSizeKey]).fileSize,
                       size < 1_048_576, let data = try? Data(contentsOf: url(path)),
                       let info = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
                        let label = info["Label"] as? String ?? entry
                        let executable = info["Program"] as? String ?? (info["ProgramArguments"] as? [String])?.first
                        let owner = bundles[label.lowercased()]?.first ?? executable.flatMap { program in
                            applications.first { inside(program, $0.path) }
                        }
                        detail = kind + " · " + label + (owner.map { " · " + $0.name } ?? "")
                    }
                }
                if let item = createCandidate(path, kind: .system, basis: detail, blocked: "组件只读") {
                    candidates.append(item)
                }
            }
        }
        return Group(id: name, name: name, subtitle: "只读 · \(candidates.count) 个项目", app: nil,
                     bundles: [], helpers: [], candidates: candidates, review: nil)
    }
    var bundled: [Candidate] = []
    let directories = [("LoginItems", "登录辅助程序"), ("LaunchAgents", "应用内 LaunchAgent"),
                       ("LaunchDaemons", "应用内 LaunchDaemon"), ("SystemExtensions", "系统扩展")]
    for app in applications where !token.cancelled {
        for (folder, kind) in directories {
            let root = app.path + "/Contents/Library/" + folder
            guard canonicalLocation(root), let names = try? files.contentsOfDirectory(atPath: root) else { continue }
            for name in names.sorted() where !name.hasPrefix(".") {
                if let item = createCandidate(root + "/" + name, kind: .system, basis: app.name + " · " + kind + " · " + name,
                                              blocked: "组件只读") { bundled.append(item) }
            }
        }
        let pluginRoot = app.path + "/Contents/PlugIns"
        if canonicalLocation(pluginRoot), let names = try? files.contentsOfDirectory(atPath: pluginRoot) {
            for name in names.sorted() where name.lowercased().hasSuffix(".appex") {
                if let item = createCandidate(pluginRoot + "/" + name, kind: .system,
                                              basis: app.name + " · 应用扩展 · " + name, blocked: "组件只读") {
                    bundled.append(item)
                }
            }
        }
    }
    groups.append(Group(id: "应用内组件", name: "应用内组件", subtitle: "只读 · \(bundled.count) 个项目", app: nil,
                        bundles: [], helpers: [], candidates: bundled, review: nil))
    return groups
}

func validBundleID(_ id: String) -> Bool {
    let parts = id.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count >= 3 && parts.allSatisfy { part in
        !part.isEmpty && part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }
}

import AppKit
import Darwin
import Foundation

struct ForceQuitRequest {
    let app: AppEntry
    let targets: [Running]

    static func allows(_ app: AppEntry) -> Bool {
        !app.bundle.hasPrefix("com.apple.") && app.bundle != productID && app.bundle != "local.appcleanuptool.preview"
            && !inside(app.path, "/System") && !inside(app.path, "/Library/Developer")
    }

    init?(app: AppEntry, running: [Running]) {
        guard Self.allows(app), canonicalLocation(app.path), Identity.read(app.path) == app.identity else { return nil }
        let targets = running.filter { Self.belongs($0, to: app) }.sorted {
            if ($0.path == app.path) != ($1.path == app.path) { return $0.path == app.path }
            return ($0.pid ?? 0) < ($1.pid ?? 0)
        }
        guard !targets.isEmpty else { return nil }
        self.app = app
        self.targets = targets
    }

    static func forGroup(_ group: Group, running: [Running], paths: Paths) -> ForceQuitRequest? {
        if let app = group.app { return ForceQuitRequest(app: app, running: running) }
        if let helper = group.residueHelper, let request = ForceQuitRequest(app: helper, running: running) { return request }

        let vendors = group.name == group.id ? [] : Set(group.bundles.compactMap { vendor(of: $0) })
        let matches = running.filter { process in
            guard group.containsResiduePath(process.path), group.containsResiduePath(process.executable) else { return false }
            return group.bundles.contains(process.bundle) || (vendor(of: process.bundle).map { vendors.contains($0) } ?? false)
        }
        for location in Set(matches.map(\.path)).sorted() {
            guard let app = AppIndex(paths: paths).readApplication(location),
                  let request = ForceQuitRequest(app: app, running: matches) else { continue }
            return request
        }
        return nil
    }

    private static func vendor(of bundle: String) -> String? {
        let parts = bundle.split(separator: ".")
        guard parts.count >= 3, !bundle.hasPrefix("com.apple.") else { return nil }
        return parts.prefix(2).joined(separator: ".")
    }

    private static func belongs(_ process: Running, to app: AppEntry) -> Bool {
        let appPath = comparableLocalPath(app.path)
        let bundlePath = comparableLocalPath(process.path)
        let executable = comparableLocalPath(process.executable)
        guard let pid = process.pid, pid > 1, pid != Int(getpid()), process.launchDate != nil,
              !process.bundle.isEmpty, bundlePath.hasSuffix(".app"),
              executable != appPath, inside(executable, appPath) else { return false }
        if bundlePath == appPath { return process.bundle == app.bundle }
        return inside(bundlePath, appPath + "/Contents") && inside(executable, bundlePath)
    }

    static func sameProcess(_ current: Running, _ saved: Running) -> Bool {
        current.pid == saved.pid && current.launchDate != nil && current.launchDate == saved.launchDate
            && current.bundle == saved.bundle && current.path == saved.path && current.executable == saved.executable
    }

    @MainActor
    func execute() async throws {
        guard canonicalLocation(app.path), Identity.read(app.path) == app.identity else {
            throw CleanupError("应用位置已变化，请重新选择后确认关闭")
        }
        var signalled: [(application: NSRunningApplication, target: Running)] = []
        var denied: [String] = []
        for target in targets {
            guard let targetPID = target.pid, let pid = pid_t(exactly: targetPID),
                  let process = NSRunningApplication(processIdentifier: pid),
                  !process.isTerminated else { continue }
            let current = Running(process)
            guard Self.sameProcess(current, target), Self.belongs(current, to: app) else {
                denied.append("身份已变化：" + target.label)
                continue
            }
            if process.forceTerminate() {
                signalled.append((process, target))
            } else if !process.isTerminated {
                denied.append("系统未关闭：" + target.label)
            }
        }

        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while signalled.contains(where: { !$0.application.isTerminated }) && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        for item in signalled where !item.application.isTerminated {
            denied.append("仍在退出：" + item.target.label)
        }
        let restarted = runningApps().filter { process in
            Self.belongs(process, to: app) && !targets.contains { Self.sameProcess(process, $0) }
        }
        if !restarted.isEmpty { denied += restarted.map { "重新启动：" + $0.label } }
        if !denied.isEmpty { throw CleanupError(denied.joined(separator: "\n")) }
    }
}

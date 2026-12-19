import Foundation

struct ProjectStorageRow: Identifiable, Sendable {
    let path: String
    let estimate: Estimate
    let depth: Int
    var id: String { path }
}

func validateProjectDirectory(_ path: String, home: String) throws {
    guard path != "/", path != home, !inside(path, "/System"), !inside(path, home + "/.Trash"),
          canonicalLocation(path), Identity.read(path)?.isDirectory == true else {
        throw CleanupError("请选择可读取的独立项目目录")
    }
}

func rankProjectStorage(_ path: String, home: String, cancelled: () -> Bool) throws -> [ProjectStorageRow] {
    try validateProjectDirectory(path, home: home)
    guard let root = Identity.read(path), let mounts = mountPoints() else {
        throw CleanupError("无法核实项目目录或挂载状态")
    }
    let projectMounts = mounts.filter { !inside(path, $0) }
    let breakdown = ["storage/evidence", "storage/logs", "output/playwright", "app-rust/target",
                     "rust-app/target", "rust-app/storage", "rust-app/storage/evidence", "rust-app/storage/logs"]
        .map { path + "/" + $0 }
        .filter { canonicalLocation($0) && Identity.read($0)?.isDirectory == true }
    var groups: [(row: ProjectStorageRow, nested: [ProjectStorageRow])] = []
    for name in try files.contentsOfDirectory(atPath: path) {
        if cancelled() { throw CancellationError() }
        let child = path + "/" + name
        guard let info = Identity.read(child), info.isDirectory else { continue }
        let details = breakdown.filter { inside($0, child) }
        let prefixes = details.map { (path: $0, prefix: comparableLocalPath($0)) }
        var sizes: [String: Int64] = [:]
        let measured = info.device == root.device
            ? estimate(child, mounts: projectMounts, cancelled: cancelled, seconds: nil) { file, allocated in
                let local = comparableLocalPath(file)
                for detail in prefixes where inside(local, detail.prefix) { sizes[detail.path, default: 0] += allocated }
            }
            : Estimate(complete: false, readable: false)
        let nested = details.map { detail in
            ProjectStorageRow(path: detail, estimate: Estimate(total: sizes[detail] ?? 0,
                              complete: measured.complete, readable: measured.readable), depth: 1)
        }
        groups.append((ProjectStorageRow(path: child, estimate: measured, depth: 0), nested.sorted(by: rankedBefore)))
    }
    if cancelled() { throw CancellationError() }
    guard Identity.read(path) == root else { throw CleanupError("项目目录在计算过程中发生变化，请重新计算") }
    return groups.sorted { rankedBefore($0.row, $1.row) }.flatMap { [$0.row] + $0.nested }
}

private func rankedBefore(_ left: ProjectStorageRow, _ right: ProjectStorageRow) -> Bool {
    let lhs = left.estimate.readable || left.estimate.total > 0 ? left.estimate.total : -1
    let rhs = right.estimate.readable || right.estimate.total > 0 ? right.estimate.total : -1
    return lhs == rhs ? left.path.localizedStandardCompare(right.path) == .orderedAscending : lhs > rhs
}

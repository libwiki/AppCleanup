import AppKit
import SwiftUI

struct LargeFilesView: View {
    @ObservedObject var model: CleanupModel

    var body: some View {
        let rows = model.visibleLargeFiles
        VStack(alignment: .leading, spacing: 0) {
            Text("大文件")
                .font(.system(size: 28, weight: .bold))
                .padding(.top, 27)
                .padding(.bottom, 17)
            scanControls
            scanStatus(rows.count)
            if rows.isEmpty {
                emptyState
            } else {
                tableHeader
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in fileRow(row) }
                    }
                }
            }
            summary
        }
        .padding(.horizontal, 23)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.surface)
    }

    private var scanControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("扫描范围").font(.caption.weight(.semibold)).foregroundStyle(Palette.muted)
            HStack(spacing: 10) {
                if model.largeFileVisited != nil {
                    Button("取消扫描") { model.cancelLargeFileScan() }
                } else {
                    Button("全盘扫描", systemImage: "internaldrive") { model.scanForLargeFiles(.wholeDisk) }
                        .buttonStyle(.borderedProminent)
                        .help("扫描本机数据卷。可选择目录扫描其它本地磁盘。")
                        .disabled(model.actionName != nil)
                }
                Button("选择目录…", systemImage: "folder") { chooseFolders() }
                    .disabled(model.largeFileVisited != nil || model.actionName != nil)
                Spacer()
                Picker("最小占用", selection: Binding(get: { model.largeFileMinimumMB }, set: model.setLargeFileMinimum)) {
                    ForEach(LargeFiles.thresholds, id: \.self) { size in
                        Text(size < 1_000 ? "\(size) MB" : "\(size / 1_000) GB").tag(size)
                    }
                }
                .fixedSize()
                .disabled(model.actionName != nil)
            }
        }
    }

    private func scanStatus(_ resultCount: Int) -> some View {
        HStack(spacing: 8) {
            if let visited = model.largeFileVisited {
                ProgressView().controlSize(.small)
                Text("正在扫描 · 已检查 \(visited.formatted()) 项")
            } else if let report = model.largeFileReport {
                Text(scopeLabel + " · 扫描完成 · \(resultCount.formatted()) 个文件")
                    .lineLimit(1).truncationMode(.middle)
                if report.unreadable > 0 {
                    Label("\(report.unreadable.formatted()) 处无法读取", systemImage: "exclamationmark.circle")
                        .foregroundStyle(Palette.amber)
                }
            } else {
                Text("扫描完成后按实际磁盘占用排序。")
            }
        }
        .font(.caption)
        .foregroundStyle(Palette.muted)
        .frame(height: 39, alignment: .center)
    }

    private var scopeLabel: String {
        switch model.largeFileScope {
        case .wholeDisk: "本机数据卷"
        case .folders(let paths):
            paths.count == 1 ? model.prettyPath(paths[0]) : "\(paths.count) 个目录"
        case nil: ""
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: Section.largeFiles.icon)
                .font(.system(size: 29, weight: .medium))
                .foregroundStyle(Palette.teal)
            if model.largeFileVisited != nil {
                Text("正在查找大文件")
            } else if model.largeFileReport != nil {
                Text("没有达到当前占用门槛的文件")
            } else {
                Text("扫描本机数据卷或选定目录")
            }
        }
        .font(.headline)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var tableHeader: some View {
        HStack(spacing: 12) {
            Text("文件").frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 31)
            Text("文件大小").frame(width: 96, alignment: .trailing)
            Label("实际占用", systemImage: "arrow.down")
                .frame(width: 105, alignment: .trailing)
            Color.clear.frame(width: 17)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(Palette.muted)
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(Palette.middle, in: RoundedRectangle(cornerRadius: 6))
    }

    private func fileRow(_ row: LargeFileRow) -> some View {
        let path = comparableLocalPath(row.path)
        let chosen = model.largeFileSelection.contains(row.id)
        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                if row.reason != nil {
                    Image(systemName: "lock.fill").foregroundStyle(Palette.muted)
                        .frame(width: 18).accessibilityLabel("仅查看")
                } else {
                    Toggle(isOn: Binding(get: { chosen }, set: { _ in model.toggleLargeFile(row) })) {
                        Text("选择 " + leaf(path))
                    }
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .frame(width: 18)
                    .disabled(!model.mutationAvailable)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(leaf(path)).font(.system(size: 13, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                    Text(model.prettyPath(path)).font(.caption.monospaced()).foregroundStyle(Palette.muted)
                        .lineLimit(1).truncationMode(.middle).help(path)
                    if let reason = row.reason {
                        Text(reason).font(.caption2).foregroundStyle(Palette.amber)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(bytes(row.snapshot.logicalBytes))
                    .font(.caption.monospacedDigit()).foregroundStyle(Palette.muted)
                    .frame(width: 96, alignment: .trailing)
                Text(bytes(row.snapshot.allocatedBytes))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .frame(width: 105, alignment: .trailing)
                Button { model.reveal(row.path) } label: { Image(systemName: "arrow.up.right.square") }
                    .buttonStyle(.plain).foregroundStyle(Palette.teal)
                    .frame(width: 17)
                    .help("在访达显示")
                    .accessibilityLabel("在访达显示 " + leaf(path))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .background(chosen ? Palette.mint : .clear)
            Divider()
        }
        .contextMenu { Button("在访达显示") { model.reveal(row.path) } }
    }

    private var summary: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                Text("已选 \(model.largeFileSelection.count) 个文件 · " + bytes(model.largeFileSelectedBytes))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("移入废纸篓…") { model.prepareLargeFileCleanup() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.largeFileSelection.isEmpty || !model.mutationAvailable)
            }
            .padding(.vertical, 13)
        }
    }

    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "扫描"
        panel.begin { response in
            guard response == .OK else { return }
            let paths = panel.urls.map { $0.standardizedFileURL.path }
            if !paths.isEmpty { model.scanForLargeFiles(.folders(paths)) }
        }
    }
}

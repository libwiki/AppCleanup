import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum Palette {
    static let rail = Color(red: 0.064, green: 0.121, blue: 0.172)
    static let railText = Color(red: 0.84, green: 0.88, blue: 0.91)
    static let railActive = Color(red: 0.013, green: 0.37, blue: 0.34)
    static let middle = Color(red: 0.933, green: 0.951, blue: 0.946)
    static let surface = Color(red: 0.980, green: 0.983, blue: 0.981)
    static let line = Color(red: 0.82, green: 0.86, blue: 0.86)
    static let ink = Color(red: 0.094, green: 0.132, blue: 0.159)
    static let muted = Color(red: 0.31, green: 0.36, blue: 0.40)
    static let teal = Color(red: 0.0, green: 0.43, blue: 0.39)
    static let mint = Color(red: 0.873, green: 0.947, blue: 0.917)
    static let amberBG = Color(red: 0.997, green: 0.945, blue: 0.817)
    static let amber = Color(red: 0.46, green: 0.258, blue: 0.0)
}

struct CleanupView: View {
    @ObservedObject var model: CleanupModel

    var body: some View {
        HStack(spacing: 0) {
            rail.frame(width: 184)
            VStack(spacing: 0) {
                if model.showsUpgradeAuthorization {
                    upgradeAuthorizationNotice
                }
                if model.section == .largeFiles {
                    LargeFilesView(model: model)
                } else {
                    HStack(spacing: 0) {
                        catalogue.frame(width: 254)
                        Rectangle().fill(Palette.line).frame(width: 1)
                        detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .frame(minWidth: 940, minHeight: 600)
        .background(Palette.surface)
        .foregroundStyle(Palette.ink)
        .tint(Palette.teal)
        .preferredColorScheme(.light)
        .dropDestination(for: URL.self) { items, _ in
            let applications = items.filter { $0.isFileURL && $0.pathExtension.lowercased() == "app" }
            guard model.section != .largeFiles, model.mutationAvailable, !applications.isEmpty else { return false }
            model.updatePreferences(.addLocations(applications.map { $0.standardizedFileURL.path }), showResult: true)
            return true
        } isTargeted: { model.dropTargeted = model.section != .largeFiles && $0 }
        .overlay {
            if model.dropTargeted {
                RoundedRectangle(cornerRadius: 11).strokeBorder(Palette.teal, lineWidth: 3).allowsHitTesting(false)
            }
        }
        .onChange(of: model.query) { _, _ in model.updateSearchSelection() }
        .task { if model.inventory == nil && !model.scanning { model.refresh() } }
        .sheet(item: $model.confirmation) { confirmation in
            if confirmation == .result {
                CleanupResultView(model: model).interactiveDismissDisabled()
            } else {
                confirmationSheet(confirmation)
            }
        }
        .alert("操作提示", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("好") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

    private var upgradeAuthorizationNotice: some View {
        HStack(alignment: .center, spacing: 12) {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text("更新后可能需要重新授权").font(.callout.weight(.semibold))
                    Text("如需清理受保护目录，请在「完全磁盘访问权限」中开启「应用清理台」。")
                        .font(.caption)
                }
            } icon: {
                Image(systemName: "lock.shield")
            }
            .foregroundStyle(Palette.amber)
            Spacer(minLength: 0)
            RemovalSettingsButton(model: model, containerDenied: true)
                .buttonStyle(.borderedProminent)
            Button("稍后") { model.showsUpgradeAuthorization = false }
        }
        .padding(.horizontal, 17).padding(.vertical, 10)
        .background(Palette.amberBG)
    }

    private var rail: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 11) {
                Image(systemName: "tray")
                    .font(.system(size: 29, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 55, height: 55)
                    .background(.linearGradient(colors: [Color(red: 0, green: 0.62, blue: 0.54), Palette.teal],
                                                startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 14))
                Text("应用清理台").font(.system(size: 19, weight: .bold)).foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 51)
            .padding(.bottom, 29)
            ForEach(Section.allCases, id: \.self) { section in
                Button {
                    model.navigate(section)
                } label: {
                    Label(section.rawValue, systemImage: section.icon)
                        .font(.system(size: 14, weight: model.section == section ? .semibold : .medium))
                        .foregroundStyle(model.section == section ? Color.white : Palette.railText)
                        .padding(.horizontal, 13)
                        .frame(maxWidth: .infinity, minHeight: 45, alignment: .leading)
                        .contentShape(Rectangle())
                        .background(model.section == section ? Palette.railActive : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.section == section ? .isSelected : [])
                .disabled(model.actionName != nil)
                .padding(.bottom, 5)
            }
            Spacer()
            if let action = model.actionName {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).colorScheme(.dark)
                        Text(action).font(.caption).foregroundStyle(Palette.railText)
                    }
                    if model.preparingDirectories {
                        Button("取消目录预览") { model.cancelDirectoryPreparation() }
                            .buttonStyle(.plain).font(.caption).foregroundStyle(.white)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 17)
            }
        }
        .padding(.horizontal, 11)
        .frame(maxHeight: .infinity)
        .background(Palette.rail)
    }

    @ViewBuilder private var catalogue: some View {
        if model.section == .preferences {
            preferenceActions
        } else {
            searchableCatalogue
        }
    }

    private var preferenceActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("扫描与保护").font(.system(size: 22, weight: .bold))
            Button("选取应用…", systemImage: "shippingbox") { pick(.application) }
            Button("添加扫描目录…", systemImage: "folder.badge.plus") { pick(.directory) }
            Button("识别废纸篓里的应用", systemImage: "trash") { model.updatePreferences(.inspectTrash) }
            Button("保护文件或目录…", systemImage: "lock.shield") { pick(.protect) }
            Button("打开隐私与安全", systemImage: "gear") { model.openPrivacySettings() }
            Spacer()
        }
        .padding(.horizontal, 15).padding(.top, 29)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.middle)
        .disabled(!model.mutationAvailable)
    }

    private enum PickerPurpose { case application, directory, protect, project }

    private func pick(_ purpose: PickerPurpose) {
        guard model.mutationAvailable else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = purpose != .protect
        panel.canChooseDirectories = purpose != .application
        panel.canChooseFiles = purpose != .directory && purpose != .project
        panel.treatsFilePackagesAsDirectories = false
        if purpose == .application { panel.allowedContentTypes = [.applicationBundle] }
        panel.prompt = purpose == .protect ? "保护" : "添加"
        panel.begin { response in
            guard response == .OK else { return }
            let paths = panel.urls.map { $0.standardizedFileURL.path }
            if purpose == .protect, let path = paths.first {
                model.updatePreferences(.protectPath(path))
            } else if purpose == .project, !paths.isEmpty {
                model.updatePreferences(.addProjects(paths))
            } else if !paths.isEmpty {
                model.updatePreferences(.addLocations(paths), showResult: purpose == .application)
            }
        }
    }

    private var searchableCatalogue: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(model.section.rawValue).font(.system(size: 22, weight: .bold))
                Spacer()
                if model.scanning {
                    Button { model.cancelScan() } label: { Image(systemName: "stop.circle") }
                        .help("取消扫描").accessibilityLabel("取消扫描")
                } else {
                    Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .help("重新扫描").accessibilityLabel("重新扫描")
                        .disabled(model.actionName != nil)
                        .keyboardShortcut("r", modifiers: .command)
                }
            }
            .font(.system(size: 16, weight: .medium))
            .buttonStyle(.plain)
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(Palette.muted)
                TextField("搜索应用或路径", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).help("清空搜索")
                }
            }
            .padding(9)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.line) }
            if model.section == .apps || model.section == .remnants {
                Button("选取或拖入应用", systemImage: "plus.circle") { pick(.application) }
                    .font(.caption).buttonStyle(.plain).foregroundStyle(Palette.teal)
                    .disabled(!model.mutationAvailable)
            }
            if model.section == .developer {
                Button("添加项目目录…", systemImage: "folder.badge.plus") { pick(.project) }
                    .font(.caption).buttonStyle(.plain).foregroundStyle(Palette.teal)
                    .disabled(!model.mutationAvailable)
            }
            if model.section == .remnants {
                Button {
                    model.sizeSort.toggle()
                    model.measure()
                } label: {
                    Label(model.sizeSort ? "按占用排序" : "按名称排序", systemImage: "arrow.up.arrow.down")
                        .font(.caption).foregroundStyle(Palette.muted)
                }
                .buttonStyle(.plain)
                .help("切换排序方式")
            }
            if model.scanning {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("正在扫描")
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(model.visibleGroups) { group in
                        let count = group.candidates.count
                        let size = model.total(group.candidates.map(\.id))
                        let sub = if model.section == .apps {
                            (group.currentlyRunning ? "运行中 · " : "") + group.subtitle
                        } else if model.section == .developer && group.id.hasPrefix("project:") {
                            group.subtitle
                        } else if model.section == .remnants && group.currentlyRunning {
                            "有项目正在使用 · \(count) 个项目"
                        } else if model.section == .remnants && group.name == group.id {
                            "应用名称未识别 · \(count) 个项目"
                        } else {
                            "\(count) 个项目" + (size.map { " · " + $0.label } ?? "")
                        }
                        catalogRow(id: group.id, name: group.name, sub: sub,
                                   icon: model.section == .developer ? "hammer" : "square.stack.3d.up",
                                   path: group.app?.path,
                                   actions: model.section == .apps || model.section == .remnants ? group : nil)
                    }
                    if model.visibleGroups.isEmpty && !model.scanning {
                        catalogMessage(model.query.isEmpty ? "未发现项目" : "没有匹配的项目")
                    }
                }
            }
            if let incomplete = model.inventory?.incomplete, !incomplete.isEmpty {
                Label("\(incomplete.count) 个目录未能读取", systemImage: "exclamationmark.circle")
                    .font(.caption2).foregroundStyle(Palette.amber)
                    .help(incomplete.joined(separator: "\n"))
            }
        }
        .padding(.horizontal, 15)
        .padding(.top, 29)
        .padding(.bottom, 14)
        .frame(maxHeight: .infinity)
        .background(Palette.middle)
    }

    private func catalogMessage(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Palette.muted)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 14)
    }

    private func catalogRow(id: String, name: String, sub: String, icon: String, path: String?, actions: Group? = nil) -> some View {
        let selected = model.chosen == id
        return Button {
            model.choose(id)
        } label: {
            HStack(spacing: 9) {
                appIcon(path, icon: icon, size: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(sub).font(.system(size: 11)).foregroundStyle(Palette.muted).lineLimit(1)
                }
                Spacer(minLength: 3)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Palette.muted)
            }
            .padding(8)
            .contentShape(Rectangle())
            .background(selected ? Palette.mint : .clear, in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(selected ? Palette.teal.opacity(0.65) : .clear) }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            if let group = actions {
                Button("卸载", role: .destructive) { model.requestQuickUninstall(group) }
                    .disabled(!model.canQuickUninstall(group))
                Button("停止", role: .destructive) { model.prepareForceQuit(group) }
                    .disabled(!model.canStop(group))
            }
        }
    }

    private func appIcon(_ path: String?, icon: String, size: CGFloat) -> some View {
        SwiftUI.Group {
            if let path {
                Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().scaledToFit()
            } else {
                Image(systemName: icon)
                    .font(.system(size: size * 0.48, weight: .medium))
                    .foregroundStyle(Palette.teal)
            }
        }
        .frame(width: size, height: size)
        .background(Color.white.opacity(0.68), in: RoundedRectangle(cornerRadius: size * 0.23))
        .accessibilityHidden(true)
    }

    @ViewBuilder private var detail: some View {
        if model.section == .preferences {
            preferencesDetail
        } else if let project = model.selectedProject {
            projectDetail(project)
        } else if let group = model.selectedGroup {
            groupDetail(group)
        } else {
            VStack(spacing: 12) {
                Image(systemName: model.section.icon).font(.system(size: 33)).foregroundStyle(Palette.teal)
                Text(model.scanning ? "正在扫描…" : "没有可显示的项目").font(.title3.weight(.semibold))
                if model.scanning { ProgressView().controlSize(.small) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func projectDetail(_ project: String) -> some View {
        let report = model.projectReports[project]
        return VStack(alignment: .leading, spacing: 0) {
            detailHeader(name: leaf(project), sub: "目录占用排行 · 只读 · " + model.prettyPath(project),
                         path: nil, icon: "chart.bar.xaxis", reveal: url(project))
                .padding(.horizontal, 20)
            HStack(spacing: 10) {
                if model.rankingProject == project {
                    ProgressView().controlSize(.small)
                    Text("正在计算目录占用").font(.caption).foregroundStyle(Palette.muted)
                    Button("取消计算") { model.cancelProjectRanking() }
                } else {
                    Button(report == nil ? "计算占用排行" : "重新计算") { model.rank(project) }
                        .buttonStyle(.borderedProminent).disabled(!model.mutationAvailable)
                }
                if let report {
                    Text("上次计算 " + report.updated.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(Palette.muted)
                }
                Spacer()
                Button("移出项目列表") { model.updatePreferences(.removeProject(project)) }
                    .disabled(!model.mutationAvailable)
            }
            .padding(.horizontal, 20).padding(.bottom, 13)
            if let report, !report.rows.isEmpty {
                listHeader("磁盘占用").padding(.horizontal, 20)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(report.rows) { row in
                            projectStorageRow(row, project: project)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            } else {
                Text(report == nil ? "计算后按占用列出项目中的目录。" : "未发现可展示的子目录。")
                    .font(.callout).foregroundStyle(Palette.muted).padding(20)
                Spacer()
            }
        }
    }

    private func projectStorageRow(_ row: ProjectStorageRow, project: String) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: row.depth == 0 ? "folder" : "arrow.turn.down.right")
                    .foregroundStyle(Palette.teal).frame(width: 17)
                Text(String(row.path.dropFirst(project.count + 1)))
                    .font(.system(size: 12, weight: row.depth == 0 ? .semibold : .regular, design: .monospaced))
                    .textSelection(.enabled)
                Spacer()
                Text(row.estimate.label).font(.system(size: 12, design: .monospaced))
                Button { model.reveal(row.path) } label: { Image(systemName: "arrow.up.right.square") }
                    .buttonStyle(.plain).help("在访达显示").accessibilityLabel("在访达显示 " + leaf(row.path))
            }
            .padding(.leading, 10 + CGFloat(row.depth) * 18).padding(.trailing, 12).padding(.vertical, 11)
            Rectangle().fill(Palette.line).frame(height: 1)
        }
    }

    private var preferencesDetail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("扫描位置与保护名单").font(.system(size: 26, weight: .bold))
                VStack(alignment: .leading, spacing: 8) {
                    Text("应用扫描位置").font(.headline)
                    Text("/Applications · ~/Applications").font(.caption.monospaced()).foregroundStyle(Palette.muted)
                    ForEach(model.preferences.scanLocations) { location in
                        preferenceRow(model.prettyPath(location.path), action: .removeLocation(location.path))
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("开发项目目录").font(.headline)
                    ForEach(model.preferences.projects, id: \.self) { path in
                        preferenceRow(model.prettyPath(path), action: .removeProject(path))
                    }
                    Button("添加项目目录…") { pick(.project) }.disabled(!model.mutationAvailable)
                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("保护的应用").font(.headline)
                    if model.preferences.protectedBundles.isEmpty { Text("暂无保护的应用").font(.caption).foregroundStyle(Palette.muted) }
                    ForEach(model.preferences.protectedBundles.sorted(), id: \.self) { bundle in
                        preferenceRow(bundle, action: .unprotectApp(bundle))
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("保护的文件与目录").font(.headline)
                    if model.preferences.protectedPaths.isEmpty { Text("暂无保护的路径").font(.caption).foregroundStyle(Palette.muted) }
                    ForEach(model.preferences.protectedPaths.sorted(), id: \.self) { path in
                        preferenceRow(model.prettyPath(path), action: .unprotectPath(path))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(25)
        }
    }

    private func preferenceRow(_ name: String, action: PreferenceChange) -> some View {
        HStack {
            Text(name).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
            Spacer()
            Button("移出名单") { model.updatePreferences(action) }.disabled(!model.mutationAvailable)
        }
    }

    private func detailHeader(name: String, sub: String, path: String?, icon: String, reveal: URL?) -> some View {
        HStack(spacing: 15) {
            appIcon(path, icon: icon, size: 53)
            VStack(alignment: .leading, spacing: 6) {
                Text(name).font(.system(size: 27, weight: .bold)).lineLimit(2)
                Text(sub).font(.system(size: 12)).foregroundStyle(Palette.muted)
                    .lineLimit(2).textSelection(.enabled)
            }
            Spacer(minLength: 12)
            if let reveal {
                Button("在访达显示") { model.reveal(reveal.path) }
                    .buttonStyle(.bordered)
            }
        }
        .padding(.top, 27)
        .padding(.bottom, 17)
    }

    private func stripe(_ message: String) -> some View {
        Label(message, systemImage: "shield")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Palette.amber)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(11)
            .background(Palette.amberBG, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityAddTraits(.isHeader)
    }

    private func listHeader(_ label: String, selectGroup: Bool = false) -> some View {
        HStack {
            if selectGroup {
                Button(model.rootsSelected ? "取消全选" : "全选") { model.toggleAllRoots() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("选择所有可清理的项目。选中目录会包括其中的内容。")
                    .disabled(!model.mutationAvailable || model.selectableRootIDs.isEmpty)
            }
            Text("项目")
            Spacer()
            Text(label)
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(Palette.muted)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Palette.middle)
    }

    private func selectable(_ id: String, name: String, enabled: Bool, reason: String?) -> some View {
        let inherited = !model.selection.contains(id) && model.selection.contains { inside(id, $0) }
        let selected = inherited || model.selection.contains(id)
        let partial = !selected && model.selection.contains { inside($0, id) }
        let symbol = enabled ? (selected ? "checkmark.square.fill" : partial ? "minus.square.fill" : "square") : "lock.square.fill"
        let label = inherited ? "已随上级目录选中" : selected ? "已选中" : partial ? "部分选中" : "未选中"
        return Button {
            model.toggle(id)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 19))
                .foregroundStyle(enabled && (selected || partial) ? Palette.teal : Palette.muted)
                .frame(width: 27, height: 28)
        }
        .buttonStyle(.plain)
        .disabled(!enabled || inherited || !model.mutationAvailable)
        .help(reason ?? (inherited ? "要单独选择，请先取消上级目录。" : selected ? "取消选择" : "选择"))
        .accessibilityLabel(name)
        .accessibilityValue(enabled ? label : "不可选")
    }

    private func groupDetail(_ group: Group) -> some View {
        let reviewCount = group.candidates.filter { $0.blocked != nil || model.protectionReason($0) != nil }.count
        let authorizationPaths = model.selectedGroupAuthorizationPaths
        let authorizationRequired = !authorizationPaths.isEmpty
        let containerDenied = authorizationPaths.contains(where: model.paths.isAppDataContainer)
        let mayAskForAuthorization = group.candidates.contains { $0.blocked == nil && model.mayRequireRemovalAuthorization($0.path) }
        let subtitle = mayAskForAuthorization ? group.subtitle.replacingOccurrences(of: "可清理", with: "可能需要系统授权") : group.subtitle
        let summary = "\(group.candidates.count) 个项目"
            + (model.total(group.candidates.map(\.id)).map { " · " + $0.label } ?? "") + " · " + subtitle
        return VStack(alignment: .leading, spacing: 0) {
            detailHeader(name: group.name, sub: summary,
                         path: group.app?.path, icon: model.section == .developer ? "hammer" : "archivebox", reveal: group.showURL)
                .padding(.horizontal, 20)
            if !model.preferences.protectedBundles.isDisjoint(with: group.bundles) {
                stripe("应用已加入保护名单").padding(.horizontal, 20).padding(.bottom, 13)
            } else if let review = group.review {
                stripe(review).padding(.horizontal, 20).padding(.bottom, 13)
            } else if reviewCount > 0 && !model.section.readOnly && !authorizationRequired {
                stripe("有 \(reviewCount) 个项目需要核对").padding(.horizontal, 20).padding(.bottom, 13)
            }
            if authorizationRequired {
                VStack(alignment: .leading, spacing: 7) {
                    RemovalAuthorizationHint(containerDenied: containerDenied)
                    HStack(spacing: 8) {
                        RemovalSettingsButton(model: model, containerDenied: containerDenied)
                        Button("授权后复查") { model.recheckSelectedGroupAfterAuthorization() }
                            .disabled(!model.mutationAvailable)
                    }
                }
                .font(.caption).padding(.horizontal, 20).padding(.bottom, 12)
            }
            if group.app?.hasBundledComponents == true {
                Label("已核实的辅助组件数据会列在下方。", systemImage: "puzzlepiece.extension")
                    .font(.caption).foregroundStyle(Palette.muted)
                    .padding(.horizontal, 20).padding(.bottom, 10)
            }
            if !model.section.readOnly, let bundle = group.app?.bundle ?? group.bundles.first {
                HStack {
                    if group.currentlyRunning {
                        let canStop = model.canStop(group)
                        if canStop || group.app.map(ForceQuitRequest.allows) == true {
                            Button(group.app == nil ? "停止后台程序…" : "强制关闭…", systemImage: "power") {
                                model.prepareForceQuit(group)
                            }
                            .disabled(!canStop)
                        }
                    }
                    if group.app != nil {
                        Menu("清理预设") {
                            Button("选择缓存和日志") { model.selectServiceFiles(includePreferences: false) }
                            Button("选择缓存、日志和偏好设置") { model.selectServiceFiles(includePreferences: true) }
                        }
                        .disabled(!model.mutationAvailable)
                    }
                    Spacer()
                    if model.preferences.protectedBundles.isDisjoint(with: group.bundles) {
                        Button("保护此应用", systemImage: "lock.shield") { model.updatePreferences(.protectApp(bundle)) }
                            .disabled(!model.mutationAvailable)
                    } else {
                        Button("查看保护名单") { model.navigate(.preferences) }
                    }
                }
                .font(.caption).padding(.horizontal, 20).padding(.bottom, 10)
            }
            if group.candidates.isEmpty {
                Text("未发现可显示的路径").foregroundStyle(Palette.muted).padding(23)
                Spacer()
            } else {
                listHeader("磁盘占用", selectGroup: !model.section.readOnly).padding(.horizontal, 20)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.treeRows) { row in
                            if row.more > 0 {
                                Button("显示更多（剩余 \(row.more) 项）") { model.showMore(row.candidate.id) }
                                    .font(.caption).padding(8).padding(.leading, CGFloat(min(8, row.depth)) * 15)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                candidateRow(row.candidate, depth: row.depth)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            if !model.section.readOnly {
                footer {
                    let total = model.total(model.selectedPaths)
                    Text("已选 \(model.selection.count) 项" + (total.map { " · " + $0.label } ?? ""))
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Button("移入废纸篓…") { model.prepareDirectoryConfirmation() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(model.selection.isEmpty || !model.mutationAvailable)
                }
            }
        }
    }

    private func candidateRow(_ candidate: Candidate, depth: Int) -> some View {
        let blocked = candidate.blocked ?? model.protectionReason(candidate)
        let title = candidate.kind == .system ? candidate.basis : depth > 0 ? leaf(candidate.path) : candidate.kind.rawValue
        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 9) {
                if candidate.canExpand {
                    if model.loadingFolders.contains(candidate.id) {
                        ProgressView().controlSize(.small).frame(width: 16, height: 28)
                    } else {
                        Button {
                            model.expand(candidate)
                        } label: {
                            Image(systemName: model.expanded[candidate.id] == nil ? "chevron.right" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold)).frame(width: 16, height: 28)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel((model.expanded[candidate.id] == nil ? "展开 " : "收起 ") + leaf(candidate.path))
                    }
                } else {
                    Color.clear.frame(width: 16, height: 28).accessibilityHidden(true)
                }
                selectable(candidate.id, name: depth == 0 ? title + " · " + leaf(candidate.path) : title,
                           enabled: blocked == nil, reason: blocked)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                    Text(model.prettyPath(candidate.path)).font(.system(size: 11, design: .monospaced))
                        .lineLimit(2).textSelection(.enabled).foregroundStyle(Palette.muted)
                    if candidate.kind != .system {
                        Text(candidateDetail(candidate, reason: blocked))
                            .font(.caption2).foregroundStyle(blocked == nil ? Palette.muted : Palette.amber)
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 4) {
                    if model.fullMeasurement == candidate.id {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.small)
                            Text("完整计算中").font(.caption)
                        }
                        Button("取消计算") { model.cancelFullMeasurement() }.font(.caption)
                    } else {
                        Text(model.estimates[candidate.id]?.label ?? "—")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                        if candidate.identity.isDirectory, let estimate = model.estimates[candidate.id],
                           !estimate.complete && estimate.readable {
                            Button("完整计算…") { model.measureFully(candidate) }.font(.caption)
                                .disabled(model.scanning || model.actionName != nil)
                        }
                    }
                }
                .padding(.top, 4)
            }
            .padding(.horizontal, 7)
            .padding(.leading, CGFloat(min(8, depth)) * 15)
            .padding(.vertical, 11)
            Rectangle().fill(Palette.line).frame(height: 1)
        }
        .contextMenu {
            if candidate.identity.isDirectory {
                Button("完整计算目录占用…") { model.measureFully(candidate) }
                    .disabled(model.scanning || model.actionName != nil || model.fullMeasurement == candidate.id)
            }
            Button("在访达显示") { model.reveal(candidate.path) }
            if candidate.kind != .system && model.protectionReason(candidate) == nil {
                Button("保护此路径") { model.updatePreferences(.protectPath(candidate.path)) }
                    .disabled(!model.mutationAvailable)
            }
            Button("复制路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(candidate.path, forType: .string)
            }
        }
    }

    private func candidateDetail(_ candidate: Candidate, reason: String?) -> String {
        let basis = reason ?? candidate.root.map { "归属目录 · " + model.prettyPath($0.path) } ?? candidate.basis
        guard let date = candidate.modifiedAt else { return basis }
        return basis + " · " + date.formatted(date: .numeric, time: .omitted)
    }

    private func footer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            Rectangle().fill(Palette.line).frame(height: 1)
            HStack(spacing: 12, content: content)
                .padding(.vertical, 13).padding(.horizontal, 20)
        }
    }

    private func confirmationSheet(_ action: Confirmation) -> some View {
        let paths: [String]
        switch action {
        case .forceQuit, .quitAndUninstall, .result: paths = []
        case .moveLargeFiles: paths = model.largeFileConfirmationRows.map { comparableLocalPath($0.path) }
        case .move: paths = model.selectedPaths
        }
        let mayAskForAuthorization = paths.contains(where: model.mayRequireRemovalAuthorization)
        let denied = paths.filter { model.directoryReviews[$0]?.removalIssue == .authorization }
        let containerDenied = denied.contains(where: model.paths.isAppDataContainer)
        return VStack(alignment: .leading, spacing: 14) {
            Label(action.title, systemImage: action.isForceQuit ? "exclamationmark.triangle" : "shield")
                .font(.title2.weight(.semibold))
            Text(action.message).font(.callout).foregroundStyle(Palette.muted)
            if !denied.isEmpty {
                RemovalAuthorizationHint(containerDenied: containerDenied)
            } else if mayAskForAuthorization {
                Text("若 macOS 询问是否允许访问，请在系统提示中确认。")
                    .font(.caption).foregroundStyle(Palette.amber)
            }
            if action.isForceQuit, let request = model.forceQuitRequest {
                if request.app.bundle == "com.figma.agent" {
                    Text("停止 Figma 字体助手后，网页端 Figma 可能暂时无法访问本机字体。")
                        .font(.caption).foregroundStyle(Palette.amber)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(request.app.name).font(.headline)
                    Text(model.prettyPath(request.app.path)).font(.system(size: 11, design: .monospaced))
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(request.targets, id: \.pid) { target in
                                Text(target.label).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }.frame(height: min(108, CGFloat(request.targets.count * 23)))
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.middle, in: RoundedRectangle(cornerRadius: 8))
            }
            if !paths.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(paths, id: \.self) { path in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(model.prettyPath(path)).font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                                if let review = model.directoryReviews[path] {
                                    if let fingerprint = review.fingerprint {
                                        Text("已预览目录内 \(fingerprint.entries) 项").font(.caption2).foregroundStyle(Palette.muted)
                                    } else {
                                        Text(review.issue ?? "无法预览目录，清理时会跳过")
                                            .font(.caption2).foregroundStyle(Palette.amber)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(11)
                }
                .frame(height: min(210, CGFloat(paths.count * 30 + model.directoryReviews.count * 13 + 15)))
                .background(Palette.middle, in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                if !denied.isEmpty {
                    RemovalSettingsButton(model: model, containerDenied: containerDenied)
                }
                Spacer()
                Button("取消", role: .cancel) { model.cancelConfirmation() }.keyboardShortcut(.cancelAction)
                Button(action.title, role: action.isForceQuit ? .destructive : nil) {
                    model.confirmation = nil
                    model.run(action)
                }.buttonStyle(.borderedProminent)
            }
        }
        .padding(23)
        .frame(width: 510)
    }
}

private struct RemovalAuthorizationHint: View {
    let containerDenied: Bool

    var body: some View {
        Label(containerDenied
              ? "打开「隐私与安全 → 完全磁盘访问权限」，开启「应用清理台」。列表里没有时，点「＋」添加。若系统要求退出，请重新打开应用后复查。"
              : "请检查该项目及其上级文件夹的访问权限，授权后复查。",
              systemImage: "lock.shield")
            .font(.caption)
            .foregroundStyle(Palette.amber)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct RemovalSettingsButton: View {
    let model: CleanupModel
    let containerDenied: Bool

    var body: some View {
        Button(containerDenied && model.supportsFullDiskAccessLink ? "打开完全磁盘访问权限" : "打开隐私与安全") {
            model.openPrivacySettings(fullDiskAccess: containerDenied)
        }
    }
}

private struct CleanupResultView: View {
    @ObservedObject var model: CleanupModel

    var body: some View {
        if let batch = model.cleanupResult {
            let retained = batch.items.filter { $0.status != .trashed }
            let moved = batch.items.count - retained.count
            let skipped = retained.contains { $0.status == .skipped }
            let denied = retained.filter { $0.removalIssue == .authorization }
            let authorizationRequired = !denied.isEmpty
            let containerDenied = denied.contains { model.paths.isAppDataContainer($0.id) }
            let reviewed = model.reviewedSkipped
            VStack(alignment: .leading, spacing: 13) {
                Label("本次清理结果", systemImage: "trash").font(.title2.weight(.semibold))
                Text("已移入废纸篓 \(moved) 项" + (retained.isEmpty ? "" : " · \(retained.count) 项未移入"))
                    .font(.callout)
                if let failures = batch.privacyFailures {
                    if failures.isEmpty {
                        Text("已重置此应用的隐私授权").font(.caption).foregroundStyle(Palette.muted)
                    } else {
                        Text("以下授权未能自动重置，可在系统设置的「隐私与安全性」核对。\n" + failures.joined(separator: "、"))
                            .font(.caption).foregroundStyle(Palette.amber).textSelection(.enabled)
                    }
                }
                if !retained.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 9) {
                            ForEach(retained) { item in
                                Text(model.prettyPath(item.id)).font(.caption.monospaced()).textSelection(.enabled)
                                Text(reviewed?.contains(item.id) == true ? "复查通过" : item.detail.isEmpty ? item.status.rawValue : item.detail)
                                    .font(.caption).foregroundStyle(Palette.muted)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(11)
                    }
                    .frame(height: min(224, CGFloat(retained.count * 44 + 14)))
                    .background(Palette.middle, in: RoundedRectangle(cornerRadius: 8))
                }
                if let reviewed {
                    Text(reviewed.isEmpty ? "已复查，暂无可清理项目" : "有 \(reviewed.count) 项可重试。移动前会再次检查。")
                        .font(.caption).foregroundStyle(Palette.muted)
                }
                if authorizationRequired {
                    RemovalAuthorizationHint(containerDenied: containerDenied)
                }
                HStack {
                    if let action = model.actionName {
                        ProgressView().controlSize(.small)
                        Text(action).font(.caption)
                    } else if skipped {
                        if authorizationRequired {
                            RemovalSettingsButton(model: model, containerDenied: containerDenied)
                        }
                        Button(authorizationRequired ? "授权后复查" : "复查跳过项") {
                            model.recheckSkipped(afterAuthorization: authorizationRequired)
                        }
                            .disabled(!model.mutationAvailable)
                    }
                    Spacer()
                    Button("完成") { model.dismissCleanupResult() }
                        .keyboardShortcut(.cancelAction).disabled(model.actionName != nil)
                    if let reviewed, !reviewed.isEmpty {
                        Button("确认移入废纸篓") { model.retryReviewedItems() }
                            .buttonStyle(.borderedProminent).disabled(!model.mutationAvailable)
                    }
                }
            }
            .padding(23)
            .frame(width: 510)
        }
    }
}

@main
struct AppCleanupDesktop: App {
    @StateObject private var model: CleanupModel
    #if APP_PREVIEW
    @NSApplicationDelegateAdaptor(PreviewLifecycle.self) private var previewLifecycle
    #endif

    init() {
        #if APP_PREVIEW
        let simulateDenial = CommandLine.arguments.contains("--authorization-fixtures")
        let paths = try! Fixtures.preview(includeLargeFiles: CommandLine.arguments.contains("--large-file-fixtures"),
                                          includePermissionContainer: simulateDenial)
        PreviewLifecycle.root = paths.home
        _model = StateObject(wrappedValue: CleanupModel(paths: paths,
                                                       engine: Fixtures.previewEngine(paths, simulateDenial: simulateDenial),
                                                       initialSection: .remnants,
                                                       simulateUpgradeAuthorization: CommandLine.arguments.contains("--upgrade-authorization-fixture")))
        #else
        _model = StateObject(wrappedValue: CleanupModel(paths: .live))
        #endif
    }

    var body: some Scene {
        Window("应用清理台", id: "main") { CleanupView(model: model) }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 1140, height: 720)
    }
}

#if APP_PREVIEW
private final class PreviewLifecycle: NSObject, NSApplicationDelegate {
    static var root: String?

    func applicationWillTerminate(_ notification: Notification) {
        if let root = Self.root { try? files.removeItem(at: url(root)) }
    }
}
#endif

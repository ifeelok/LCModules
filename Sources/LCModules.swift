import Combine
import Foundation
import ObjectiveC
import SwiftUI
import UIKit
import UniformTypeIdentifiers

let lcModulesVersion = "0.1.6"

@_silgen_name("LCModulesOwnPath")
func lcModulesOwnPath() -> UnsafePointer<CChar>

@_silgen_name("LCModulesCheckSignature")
func lcModulesCheckSignature(_ path: UnsafePointer<CChar>) -> Bool

@_cdecl("LCModulesStart")
public func lcModulesStart() {
    Task { @MainActor in ModulesState.shared.reload() }
}

@_cdecl("LCModulesTabViewController")
public func lcModulesTabViewController() -> UIViewController {
    MainActor.assumeIsolated {
        UIHostingController(rootView: ModulesView())
    }
}

// MARK: - Models

struct ModuleItem: Identifiable, Hashable {
    var url: URL
    var folder: String
    var name: String
    var isFramework: Bool
    var enabled: Bool
    var size: Int64
    var modified: Date
    var signed: Bool?
    var id: String { url.path }
    var displayName: String {
        var text = name
        if text.hasSuffix(".disabled") { text = String(text.dropLast(9)) }
        return text
    }
    var binaryURL: URL {
        guard isFramework else { return url }
        return Bundle(url: url)?.executableURL ?? url
    }
}

struct ModuleFolder: Identifiable {
    var name: String
    var items: [ModuleItem]
    var id: String { name }
}

// MARK: - State

@MainActor
final class ModulesState: ObservableObject {
    static let shared = ModulesState()
    @Published var folders: [ModuleFolder] = []
    @Published var message: String?
    @Published var signingIDs: Set<String> = []
    @Published var latestPluginVersion: String?
    @Published var pluginUpdateURL: URL?
    @Published var updatingPlugin = false
    private var didAutoCheckPlugin = false

    var tweaksURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tweaks")
    }

    var unsignedItems: [ModuleItem] {
        folders.flatMap(\.items).filter { $0.signed == false }
    }

    func reload() {
        let fm = FileManager.default
        let root = tweaksURL
        var names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        names = names.filter { name in
            var isDir: ObjCBool = false
            return fm.fileExists(
                atPath: root.appendingPathComponent(name).path,
                isDirectory: &isDir) && isDir.boolValue
        }
        let priority = ["UIAddOns", "global"]
        names.sort {
            let a = priority.firstIndex(of: $0) ?? 99
            let b = priority.firstIndex(of: $1) ?? 99
            if a != b { return a < b }
            return $0.localizedStandardCompare($1) == .orderedAscending
        }
        folders = ([""] + names).map { folder in
            let dir = root.appendingPathComponent(folder)
            let files = (try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys:
                    [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]))
                ?? []
            var items: [ModuleItem] = []
            for file in files {
                var base = file.lastPathComponent
                let enabled = !base.hasSuffix(".disabled")
                if !enabled { base = String(base.dropLast(9)) }
                let isFramework = base.hasSuffix(".framework")
                guard isFramework || base.hasSuffix(".dylib") else { continue }
                let values = try? file.resourceValues(forKeys:
                    [.fileSizeKey, .contentModificationDateKey])
                var size = Int64(values?.fileSize ?? 0)
                if isFramework {
                    size = Self.directorySize(file)
                }
                items.append(ModuleItem(
                    url: file, folder: folder, name: file.lastPathComponent,
                    isFramework: isFramework, enabled: enabled, size: size,
                    modified: values?.contentModificationDate ?? .distantPast,
                    signed: nil))
            }
            items.sort { $0.modified > $1.modified }
            return ModuleFolder(name: folder, items: items)
        }
        checkSignatures()
    }

    private static func directorySize(_ url: URL) -> Int64 {
        var total: Int64 = 0
        if let walker = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let file as URL in walker {
                total += Int64((try? file.resourceValues(
                    forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
        }
        return total
    }

    private func checkSignatures() {
        let snapshot = folders
        Task.detached(priority: .userInitiated) {
            var result: [String: Bool] = [:]
            for folder in snapshot {
                for item in folder.items {
                    result[item.id] = item.binaryURL.path.withCString {
                        lcModulesCheckSignature($0)
                    }
                }
            }
            await MainActor.run {
                defer { self.applyBadge() }
                for index in self.folders.indices {
                    for itemIndex in self.folders[index].items.indices {
                        let id = self.folders[index].items[itemIndex].id
                        if let value = result[id] {
                            self.folders[index].items[itemIndex].signed = value
                        }
                    }
                }
            }
        }
    }

    func applyBadge() {
        let count = unsignedItems.count
        let selector = NSSelectorFromString("setBadge:forTab:")
        guard let cls = NSClassFromString("LCUITweakHelper"),
              let method = class_getClassMethod(cls, selector) else { return }
        typealias Fn = @convention(c) (AnyClass, Selector, NSString?, NSString) -> Bool
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        _ = fn(cls, selector, count > 0 ? "\(count)" as NSString : nil,
               "lcmodules")
    }

    // MARK: Signing via LiveContainer's internal signer

    func sign(_ items: [ModuleItem]) {
        let targets = items.filter { !signingIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        guard let cls = NSClassFromString("LCUtils") else {
            message = "找不到 LC 签名接口，请确认 LiveContainer 版本"
            return
        }
        let selector = NSSelectorFromString(
            "signFilesWithURLs:completionHandler:")
        guard let method = class_getClassMethod(cls, selector) else {
            message = "LC 签名接口不存在，请确认 LiveContainer 版本"
            return
        }
        typealias Fn = @convention(c) (
            AnyClass, Selector, NSArray,
            @escaping (Bool, NSError?) -> Void) -> AnyObject?
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        for item in targets { signingIDs.insert(item.id) }
        let urls = targets.map { $0.binaryURL } as NSArray
        _ = fn(cls, selector, urls) { [weak self] success, error in
            Task { @MainActor in
                guard let self else { return }
                for item in targets { self.signingIDs.remove(item.id) }
                if success {
                    self.message = "已签名 \(targets.count) 个模块，重启 LiveContainer 生效"
                } else {
                    self.message = "签名失败：\(error?.localizedDescription ?? "未知错误")（确认已导入证书）"
                }
                self.reload()
            }
        }
    }

    // MARK: File operations

    func toggleEnabled(_ item: ModuleItem) {
        let fm = FileManager.default
        let destination: URL
        if item.enabled {
            destination = item.url.appendingPathExtension("disabled")
        } else {
            destination = item.url.deletingPathExtension()
        }
        do {
            try fm.moveItem(at: item.url, to: destination)
        } catch {
            message = "操作失败：\(error.localizedDescription)"
        }
        reload()
    }

    func delete(_ items: [ModuleItem]) {
        for item in items {
            try? FileManager.default.removeItem(at: item.url)
        }
        reload()
    }

    func rename(_ item: ModuleItem, to newName: String) {
        var name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let suffix = item.isFramework ? ".framework" : ".dylib"
        if !name.hasSuffix(suffix) { name += suffix }
        if !item.enabled { name += ".disabled" }
        let destination = item.url.deletingLastPathComponent()
            .appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: item.url, to: destination)
        } catch {
            message = "重命名失败：\(error.localizedDescription)"
        }
        reload()
    }

    func move(_ item: ModuleItem, toFolder folder: String) {
        let destination = tweaksURL.appendingPathComponent(folder)
            .appendingPathComponent(item.name)
        do {
            try FileManager.default.moveItem(at: item.url, to: destination)
        } catch {
            message = "移动失败：\(error.localizedDescription)"
        }
        reload()
    }

    func importFromLink(_ link: String, toFolder folder: String) {
        guard let url = URL(string: link.trimmingCharacters(
                in: .whitespacesAndNewlines)),
              url.scheme?.hasPrefix("http") == true else {
            message = "链接无效"
            return
        }
        Task {
            do {
                let (file, _) = try await URLSession.shared.download(from: url)
                var name = url.lastPathComponent
                if !name.hasSuffix(".dylib") { name += ".dylib" }
                let destination = tweaksURL.appendingPathComponent(folder)
                    .appendingPathComponent(name)
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: file, to: destination)
                reload()
                message = "已导入 \(name)，记得签名"
            } catch {
                message = "下载失败：\(error.localizedDescription)"
            }
        }
    }

    func createFolder(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        do {
            try FileManager.default.createDirectory(
                at: tweaksURL.appendingPathComponent(trimmed),
                withIntermediateDirectories: true)
        } catch {
            message = "新建失败：\(error.localizedDescription)"
        }
        reload()
    }

    func importFiles(_ urls: [URL], toFolder folder: String) {
        let fm = FileManager.default
        var imported = 0
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let destination = tweaksURL.appendingPathComponent(folder)
                .appendingPathComponent(url.lastPathComponent)
            try? fm.removeItem(at: destination)
            do {
                try fm.copyItem(at: url, to: destination)
                imported += 1
            } catch {
                message = "导入失败：\(error.localizedDescription)"
            }
        }
        if imported > 0 {
            message = "已导入 \(imported) 个模块到 \(folder)，记得签名"
        }
        reload()
    }

    // MARK: Plugin self-update

    func checkPluginUpdate(manual: Bool = false) async {
        if !manual {
            guard !didAutoCheckPlugin else { return }
            didAutoCheckPlugin = true
        }
        guard let url = URL(string:
            "https://github.com/ifeelok/LCModules/releases/latest")
        else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        guard let (_, response) = try? await URLSession.shared
                .data(for: request),
              let finalURL = response.url,
              let tag = finalURL.pathComponents.last,
              tag.hasPrefix("v") else {
            if manual { message = "检查更新失败，请稍后再试" }
            return
        }
        let version = String(tag.dropFirst())
        guard version.compare(lcModulesVersion, options: .numeric)
                == .orderedDescending else {
            if manual { message = "已是最新版 v\(lcModulesVersion)" }
            return
        }
        latestPluginVersion = version
        pluginUpdateURL = URL(string:
            "https://github.com/ifeelok/LCModules/releases/download/"
            + "\(tag)/LCModules.dylib")
        if manual { message = "发现新版 v\(version)，点顶部横幅更新" }
    }

    func updatePlugin() {
        guard let pluginUpdateURL, !updatingPlugin else { return }
        updatingPlugin = true
        Task {
            defer { updatingPlugin = false }
            do {
                let (file, _) = try await URLSession.shared
                    .download(from: pluginUpdateURL)
                let data = try Data(contentsOf: file)
                let ownPath = String(cString: lcModulesOwnPath())
                try data.write(to: URL(fileURLWithPath: ownPath),
                               options: .atomic)
                latestPluginVersion = nil
                message = "已更新到最新版。请在模块页给 LCModules 重新签名，然后彻底退出并重开 LiveContainer 生效。"
                reload()
            } catch {
                message = "插件更新失败：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - UI

struct ModulesView: View {
    @ObservedObject private var state = ModulesState.shared
    @State private var query = ""
    @State private var editMode = false
    @State private var selection: Set<String> = []
    @State private var detailItem: ModuleItem?
    @State private var renameItem: ModuleItem?
    @State private var renameText = ""
    @State private var shareItem: ModuleItem?
    @State private var deleteItems: [ModuleItem] = []
    @State private var importingFolder: String?
    @State private var newFolderText = ""
    @State private var showNewFolder = false
    @State private var linkFolder: String?
    @State private var linkText = ""
    @AppStorage("LCModules.collapsed") private var collapsedRaw = "global"
    @State private var filter = "all"

    private var visibleFolders: [ModuleFolder] {
        state.folders.compactMap { folder in
            var items = folder.items
            if filter == "unsigned" {
                items = items.filter { $0.signed == false }
            } else if filter == "disabled" {
                items = items.filter { !$0.enabled }
            }
            if !query.isEmpty {
                items = items.filter {
                    $0.displayName.localizedCaseInsensitiveContains(query)
                }
            }
            if items.isEmpty && (filter != "all" || !query.isEmpty) {
                return nil
            }
            return ModuleFolder(name: folder.name, items: items)
        }
    }

    private func isCollapsed(_ folder: ModuleFolder) -> Bool {
        guard query.isEmpty, filter == "all" else { return false }
        return collapsedRaw.split(separator: "|")
            .map(String.init).contains(folder.name.isEmpty ? "<root>" : folder.name)
    }

    private func toggleCollapsed(_ folder: ModuleFolder) {
        let key = folder.name.isEmpty ? "<root>" : folder.name
        var set = collapsedRaw.split(separator: "|").map(String.init)
        if set.contains(key) {
            set.removeAll { $0 == key }
        } else {
            set.append(key)
        }
        collapsedRaw = set.joined(separator: "|")
    }

    private var selectedItems: [ModuleItem] {
        state.folders.flatMap(\.items).filter { selection.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18, pinnedViews: [.sectionHeaders]) {
                    if let version = state.latestPluginVersion {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.down.circle.fill")
                            Text("插件有新版 v\(version)")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Button(state.updatingPlugin ? "更新中…" : "更新插件") {
                                state.updatePlugin()
                            }
                            .font(.subheadline.weight(.semibold))
                            .disabled(state.updatingPlugin)
                        }
                        .padding(12)
                        .background(Color.blue.opacity(0.15),
                                    in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.blue)
                    }

                    if !state.unsignedItems.isEmpty && !editMode {
                        Button {
                            state.sign(state.unsignedItems)
                        } label: {
                            Label("签全部未签名的（\(state.unsignedItems.count)）",
                                  systemImage: "signature")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }

                    HStack(spacing: 8) {
                        ForEach([("all", "全部"), ("unsigned", "未签名"),
                                 ("disabled", "已禁用")], id: \.0) { value, title in
                            Button(title) { filter = value }
                                .font(.subheadline.weight(
                                    filter == value ? .semibold : .regular))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(filter == value
                                    ? Color.accentColor
                                    : Color.secondary.opacity(0.12),
                                    in: Capsule())
                                .foregroundStyle(filter == value
                                    ? Color.white : Color.primary)
                        }
                        Spacer()
                    }

                    ForEach(visibleFolders) { folder in
                        Section {
                            folderItems(folder)
                        } header: {
                            folderHeader(folder)
                                .padding(.vertical, 6)
                                .background(Color(.systemGroupedBackground))
                        }
                    }

                    Button {
                        Task { await state.checkPluginUpdate(manual: true) }
                    } label: {
                        Text("LCModules v\(lcModulesVersion)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("模块")
            .searchable(text: $query, prompt: "搜索模块")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(editMode ? "完成" : "多选") {
                        editMode.toggle()
                        selection = []
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showNewFolder = true
                        } label: {
                            Label("新建文件夹", systemImage: "folder.badge.plus")
                        }
                        Button {
                            state.reload()
                        } label: {
                            Label("刷新", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if editMode {
                    HStack(spacing: 12) {
                        Text("已选 \(selection.count)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("签名") { state.sign(selectedItems) }
                            .disabled(selection.isEmpty)
                        Button("删除", role: .destructive) {
                            deleteItems = selectedItems
                        }
                        .disabled(selection.isEmpty)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.bar)
                }
            }
            .refreshable { state.reload() }
            .task {
                state.reload()
                await state.checkPluginUpdate()
            }
            .sheet(item: $detailItem) { item in detailView(item) }
            .sheet(item: $shareItem) { item in
                ShareSheet(items: [item.url])
            }
            .fileImporter(
                isPresented: Binding(
                    get: { importingFolder != nil },
                    set: { if !$0 { importingFolder = nil } }),
                allowedContentTypes: [.data],
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result,
                   let folder = importingFolder {
                    state.importFiles(urls, toFolder: folder)
                }
                importingFolder = nil
            }
            .alert("从链接下载 dylib", isPresented: Binding(
                get: { linkFolder != nil },
                set: { if !$0 { linkFolder = nil } }
            )) {
                TextField("dylib 链接", text: $linkText)
                Button("取消", role: .cancel) { linkFolder = nil }
                Button("下载") {
                    if let folder = linkFolder {
                        state.importFromLink(linkText, toFolder: folder)
                    }
                    linkFolder = nil
                }
            } message: {
                Text("已自动填入剪贴板内容，确认后下载到该文件夹")
            }
            .alert("重命名", isPresented: Binding(
                get: { renameItem != nil },
                set: { if !$0 { renameItem = nil } }
            )) {
                TextField("新名字", text: $renameText)
                Button("取消", role: .cancel) { renameItem = nil }
                Button("确定") {
                    if let item = renameItem {
                        state.rename(item, to: renameText)
                    }
                    renameItem = nil
                }
            }
            .alert("新建文件夹", isPresented: $showNewFolder) {
                TextField("文件夹名（如应用 Bundle ID）", text: $newFolderText)
                Button("取消", role: .cancel) { newFolderText = "" }
                Button("创建") {
                    state.createFolder(newFolderText)
                    newFolderText = ""
                }
            }
            .confirmationDialog(
                "删除 \(deleteItems.count) 个模块？",
                isPresented: Binding(
                    get: { !deleteItems.isEmpty },
                    set: { if !$0 { deleteItems = [] } }),
                titleVisibility: .visible
            ) {
                Button("删除", role: .destructive) {
                    state.delete(deleteItems)
                    deleteItems = []
                    selection = []
                }
                Button("取消", role: .cancel) { deleteItems = [] }
            }
            .alert("提示", isPresented: Binding(
                get: { state.message != nil },
                set: { if !$0 { state.message = nil } }
            )) {
                Button("好", role: .cancel) { state.message = nil }
            } message: {
                Text(state.message ?? "")
            }
        }
    }

    @ViewBuilder
    private func folderHeader(_ folder: ModuleFolder) -> some View {
        HStack {
            Button {
                withAnimation { toggleCollapsed(folder) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isCollapsed(folder)
                          ? "chevron.right" : "chevron.down")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                    Text(folder.name.isEmpty ? "Tweaks 根目录" : folder.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                }
            }
            .buttonStyle(.plain)
            Text("\(folder.items.count)")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.15), in: Capsule())
                .foregroundStyle(.secondary)
            let unsigned = folder.items.filter { $0.signed == false }.count
            if unsigned > 0 {
                Text("\(unsigned) 未签名")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.red.opacity(0.15), in: Capsule())
                    .foregroundStyle(.red)
            }
            Spacer()
            Menu {
                Button {
                    importingFolder = folder.name
                } label: {
                    Label("从文件导入", systemImage: "doc.badge.plus")
                }
                Button {
                    linkText = UIPasteboard.general.string ?? ""
                    linkFolder = folder.name
                } label: {
                    Label("从链接下载", systemImage: "link.badge.plus")
                }
            } label: {
                Label("导入", systemImage: "square.and.arrow.down")
                    .font(.subheadline)
            }
        }
    }

    @ViewBuilder
    private func folderItems(_ folder: ModuleFolder) -> some View {
        if isCollapsed(folder) {
            EmptyView()
        } else if folder.items.isEmpty {
            Text("暂无模块")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 18))
        } else {
            ForEach(folder.items) { item in
                swipeRow(item)
            }
        }
    }

    @State private var swipeOffsets: [String: CGFloat] = [:]

    @ViewBuilder
    private func swipeRow(_ item: ModuleItem) -> some View {
        let offset = swipeOffsets[item.id] ?? 0
        ZStack(alignment: .trailing) {
            HStack(spacing: 8) {
                Button {
                    swipeOffsets[item.id] = 0
                    state.sign([item])
                } label: {
                    Image(systemName: "signature")
                        .frame(width: 52, height: 52)
                        .background(Color.blue, in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.white)
                }
                Button {
                    swipeOffsets[item.id] = 0
                    deleteItems = [item]
                } label: {
                    Image(systemName: "trash")
                        .frame(width: 52, height: 52)
                        .background(Color.red, in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.white)
                }
            }
            .opacity(offset < -20 ? 1 : 0)
            row(item)
                .offset(x: offset)
                .gesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { value in
                            guard abs(value.translation.width)
                                    > abs(value.translation.height)
                            else { return }
                            swipeOffsets[item.id] = min(
                                0, max(-124, value.translation.width))
                        }
                        .onEnded { value in
                            withAnimation(.spring(duration: 0.25)) {
                                swipeOffsets[item.id] =
                                    value.translation.width < -60 ? -124 : 0
                            }
                        })
        }
    }

    @ViewBuilder
    private func row(_ item: ModuleItem) -> some View {
        HStack(spacing: 12) {
            if editMode {
                Image(systemName: selection.contains(item.id)
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selection.contains(item.id)
                                     ? Color.accentColor : .secondary)
                    .font(.title3)
            }
            Image(systemName: item.isFramework
                  ? "shippingbox" : "puzzlepiece.extension")
                .font(.title3)
                .foregroundStyle(item.enabled ? Color.accentColor : .secondary)
                .frame(width: 32, height: 32)
                .background(Color.secondary.opacity(0.1),
                            in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.displayName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(item.enabled ? .primary : .secondary)
                HStack(spacing: 6) {
                    signBadge(item)
                    Text(ByteCountFormatter.string(
                        fromByteCount: item.size, countStyle: .file))
                        .lineLimit(1)
                        .fixedSize()
                    Text(item.modified.formatted(
                        .dateTime.month(.twoDigits).day(.twoDigits)
                            .hour(.twoDigits(amPM: .omitted))
                            .minute(.twoDigits)))
                        .lineLimit(1)
                        .fixedSize()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if state.signingIDs.contains(item.id) {
                ProgressView()
            } else if item.signed == false && !editMode {
                Button { state.sign([item]) } label: {
                    Image(systemName: "signature")
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .fixedSize()
            }
            if !editMode {
                Toggle("", isOn: Binding(
                    get: { item.enabled },
                    set: { _ in state.toggleEnabled(item) }))
                    .labelsHidden()
                    .scaleEffect(0.8)
                    .frame(width: 42)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 18))
        .overlay(alignment: .leading) {
            if item.signed == false {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.red)
                    .frame(width: 4)
                    .padding(.vertical, 10)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 18))
        .onTapGesture {
            if editMode {
                if selection.contains(item.id) {
                    selection.remove(item.id)
                } else {
                    selection.insert(item.id)
                }
            } else {
                detailItem = item
            }
        }
        .contextMenu {
            Button { state.sign([item]) } label: {
                Label("签名", systemImage: "signature")
            }
            Button {
                renameText = item.displayName
                renameItem = item
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            Menu {
                ForEach(state.folders.map(\.name).filter { $0 != item.folder },
                        id: \.self) { folder in
                    Button(folder.isEmpty ? "Tweaks 根目录" : folder) { state.move(item, toFolder: folder) }
                }
            } label: {
                Label("移动到", systemImage: "folder")
            }
            Button { shareItem = item } label: {
                Label("分享导出", systemImage: "square.and.arrow.up")
            }
            Button(role: .destructive) {
                deleteItems = [item]
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func signBadge(_ item: ModuleItem) -> some View {
        switch item.signed {
        case .some(true):
            Label("已签名", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
                .lineLimit(1)
                .fixedSize()
        case .some(false):
            Label("未签名", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .lineLimit(1)
                .fixedSize()
        case .none:
            Text("检查中…").lineLimit(1).fixedSize()
        }
    }

    @ViewBuilder
    private func detailView(_ item: ModuleItem) -> some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 8) {
                        Text("签名状态")
                        Spacer()
                        signBadge(item)
                    }
                    infoRow("文件夹", item.folder.isEmpty ? "Tweaks 根目录" : item.folder)
                    infoRow("大小", ByteCountFormatter.string(
                        fromByteCount: item.size, countStyle: .file))
                    infoRow("修改时间", item.modified.formatted(
                        date: .abbreviated, time: .standard))
                    infoRow("状态", item.enabled ? "已启用" : "已禁用")
                    infoRow("路径", item.url.path)
                }
                Section {
                    Button {
                        state.sign([item])
                        detailItem = nil
                    } label: {
                        Label("签名此模块", systemImage: "signature")
                    }
                    Button {
                        state.toggleEnabled(item)
                        detailItem = nil
                    } label: {
                        Label(item.enabled ? "禁用" : "启用",
                              systemImage: item.enabled
                                ? "pause.circle" : "play.circle")
                    }
                    Button {
                        shareItem = item
                        detailItem = nil
                    } label: {
                        Label("分享导出", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        let parent = item.url.deletingLastPathComponent()
                        if let url = URL(string:
                            "shareddocuments://" + parent.path) {
                            UIApplication.shared.open(url)
                        }
                        detailItem = nil
                    } label: {
                        Label("在文件 App 打开所在文件夹",
                              systemImage: "folder")
                    }
                    Button(role: .destructive) {
                        deleteItems = [item]
                        detailItem = nil
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
            .navigationTitle(item.displayName)
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(
        _ controller: UIActivityViewController, context: Context) {}
}

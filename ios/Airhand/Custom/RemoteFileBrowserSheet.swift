// Native iOS Remote File Browser:
// Reuses the fork's end-to-end encrypted `FileManager` (`FsRequest` / `FsResponse`) protocol
// over the active Noise session to browse, search, download (Share Sheet / Save to Files),
// upload (from iOS Files), create folders, and delete remote files on macOS / Windows / Linux hosts.

import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct RemoteFsEntry: Identifiable, Hashable {
    let name: String
    let path: String
    let isDir: Bool
    let size: UInt64
    let mtime: UInt64?

    var id: String { path }

    static func from(_ json: JSON) -> RemoteFsEntry? {
        guard let name = json.str("name"), let path = json.str("path") else { return nil }
        let isDir = json.bool("isDir")
        let size = (json["size"] as? NSNumber)?.uint64Value ?? 0
        let mtime = (json["mtime"] as? NSNumber)?.uint64Value
        return RemoteFsEntry(name: name, path: path, isDir: isDir, size: size, mtime: mtime)
    }
}

private struct TransferProgress: Identifiable {
    let id = UUID()
    let name: String
    let direction: Direction
    var done: UInt64
    var total: UInt64
    let startedAt: Date
    var error: String?

    enum Direction { case download, upload }

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, Double(done) / Double(total))
    }

    var speedText: String {
        let elapsed = max(0.25, Date().timeIntervalSince(startedAt))
        let bps = Double(done) / elapsed
        if bps >= 1024 * 1024 {
            return String(format: "%.1f MB/s", bps / (1024 * 1024))
        }
        return String(format: "%.0f KB/s", bps / 1024)
    }
}

private func fmtBytes(_ n: UInt64) -> String {
    let f = ByteCountFormatter()
    f.countStyle = .file
    return f.string(fromByteCount: Int64(min(n, UInt64(Int64.max))))
}

private func joinRemotePath(_ dir: String, _ name: String) -> String {
    let sep = dir.contains("\\") ? "\\" : "/"
    if dir.hasSuffix(sep) { return dir + name }
    return dir + sep + name
}

private func parentRemotePath(_ path: String) -> String? {
    let isWin = path.contains("\\")
    let sep: Character = isWin ? "\\" : "/"
    let trimmed = path.count > 1 && path.last == sep ? String(path.dropLast()) : path
    if isWin {
        // Drive root like "C:" or "C:\"
        if trimmed.count <= 2 && trimmed.hasSuffix(":") { return nil }
        guard let idx = trimmed.lastIndex(of: "\\") else { return nil }
        let head = String(trimmed[..<idx])
        return head.hasSuffix(":") ? head + "\\" : head
    } else {
        if trimmed == "/" || trimmed.isEmpty { return nil }
        guard let idx = trimmed.lastIndex(of: "/") else { return nil }
        return idx == trimmed.startIndex ? "/" : String(trimmed[..<idx])
    }
}

private func remoteBreadcrumbs(_ path: String) -> [(label: String, path: String)] {
    let isWin = path.contains("\\")
    if isWin {
        let parts = path.split(separator: "\\", omittingEmptySubsequences: true).map(String.init)
        var acc = ""
        var out: [(String, String)] = []
        for (i, part) in parts.enumerated() {
            acc = i == 0 ? (part.hasSuffix(":") ? part + "\\" : part) : joinRemotePath(acc, part)
            out.append((part, acc))
        }
        return out
    } else {
        var out: [(String, String)] = [("/", "/")]
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var acc = ""
        for part in parts {
            acc += "/" + part
            out.append((part, acc))
        }
        return out
    }
}

struct RemoteFileBrowserSheet: View {
    enum SortMode: String, CaseIterable {
        case name = "名称"
        case mtime = "修改时间"
        case size = "大小"
    }

    let app: AppModel
    @Bindable var session: RemoteSession
    let onClose: () -> Void

    @State private var roots: [RemoteFsEntry] = []
    @State private var homePath = ""
    @State private var currentPath = ""
    @State private var entries: [RemoteFsEntry] = []
    @State private var loading = false
    @State private var loadSeq = 0
    @State private var errorText: String?
    @State private var searchText = ""
    @State private var showHidden = false
    @State private var sortMode: SortMode = .name
    @State private var sortAsc = true
    @State private var transfer: TransferProgress?
    @State private var transferTask: Task<Void, Never>?
    @State private var showUploadPicker = false
    @State private var showPhotoPicker = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var pendingUploadURLs: [URL] = []
    @State private var overwriteConflictNames: [String] = []
    @State private var showOverwriteConfirm = false
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var actionEntry: RemoteFsEntry?
    @State private var renamingEntry: RemoteFsEntry?
    @State private var renameText = ""
    @State private var deletingEntry: RemoteFsEntry?
    @State private var shareURL: URL?

    private var filteredEntries: [RemoteFsEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries
            .filter { showHidden || !$0.name.hasPrefix(".") }
            .filter { q.isEmpty || $0.name.lowercased().contains(q) }
            .sorted { a, b in
                if a.isDir != b.isDir { return a.isDir }
                let ordered: Bool
                switch sortMode {
                case .name:
                    ordered = a.name.localizedStandardCompare(b.name) == .orderedAscending
                case .mtime:
                    let am = a.mtime ?? 0, bm = b.mtime ?? 0
                    ordered = am == bm ? (a.name.localizedStandardCompare(b.name) == .orderedAscending) : (am < bm)
                case .size:
                    ordered = a.size == b.size ? (a.name.localizedStandardCompare(b.name) == .orderedAscending) : (a.size < b.size)
                }
                return sortAsc ? ordered : !ordered
            }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !roots.isEmpty {
                    rootsStrip
                }
                if !currentPath.isEmpty {
                    breadcrumbStrip
                }
                if let tr = transfer {
                    transferBanner(tr)
                }
                if let err = errorText {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warn)
                        Text(err).font(.caption).foregroundStyle(Theme.text).lineLimit(2)
                        Spacer()
                        Button("重试") { Task { await refresh() } }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.c3)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Theme.warn.opacity(0.14))
                }
                listContent
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("远端文件 · \(session.hostName)")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索当前目录文件")
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if let parent = parentRemotePath(currentPath) {
                        Button {
                            Task { await loadDir(parent) }
                        } label: {
                            Image(systemName: "chevron.backward")
                        }
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showUploadPicker = true
                        } label: {
                            Label("从「文件」上传", systemImage: "doc.badge.plus")
                        }
                        Button {
                            showPhotoPicker = true
                        } label: {
                            Label("上传相册照片/视频", systemImage: "photo.on.rectangle.angled")
                        }
                    } label: {
                        Image(systemName: "arrow.up.doc")
                    }
                    .disabled(currentPath.isEmpty || transfer != nil || session.viewOnly)

                    Menu {
                        Button {
                            newFolderName = ""
                            showNewFolder = true
                        } label: {
                            Label("新建文件夹", systemImage: "folder.badge.plus")
                        }
                        .disabled(currentPath.isEmpty || session.viewOnly)

                        Menu("排序方式（\(sortMode.rawValue)\(sortAsc ? " ↑" : " ↓")）") {
                            ForEach(SortMode.allCases, id: \.self) { mode in
                                Button {
                                    if sortMode == mode { sortAsc.toggle() }
                                    else { sortMode = mode; sortAsc = (mode == .name) }
                                } label: {
                                    Label(mode.rawValue + (sortMode == mode ? (sortAsc ? " ↑" : " ↓") : ""),
                                          systemImage: sortMode == mode ? "checkmark" : "arrow.up.arrow.down")
                                }
                            }
                        }

                        Toggle(isOn: $showHidden) {
                            Label("显示隐藏文件", systemImage: "eye")
                        }

                        Button {
                            Task { await refresh() }
                        } label: {
                            Label("刷新目录", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }

                    Button(action: onClose) {
                        Image(systemName: "xmark")
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .task { await bootstrap() }
        .onDisappear {
            transferTask?.cancel()
            transferTask = nil
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $pickedPhotos, maxSelectionCount: 20, matching: .any(of: [.images, .videos]))
        .onChange(of: pickedPhotos) { _, items in
            guard !items.isEmpty else { return }
            pickedPhotos = []
            Task { await exportAndQueuePhotos(items) }
        }
        .fileImporter(isPresented: $showUploadPicker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                queueUpload(urls)
            case .failure(let err):
                errorText = err.localizedDescription
            }
        }
        .alert("新建文件夹", isPresented: $showNewFolder) {
            TextField("文件夹名称", text: $newFolderName)
            Button("创建") {
                let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                if isValidFileName(name) {
                    Task { await createFolder(name) }
                } else {
                    errorText = "名称不能包含 / \\ 或为 . / .."
                }
            }
            Button("取消", role: .cancel) {}
        }
        .alert("重命名", isPresented: Binding(get: { renamingEntry != nil }, set: { if !$0 { renamingEntry = nil } })) {
            TextField("新名称", text: $renameText)
            Button("保存") {
                if let entry = renamingEntry {
                    let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if isValidFileName(trimmed) {
                        Task { await renameEntry(entry, to: trimmed) }
                    } else {
                        errorText = "名称不能包含 / \\ 或为 . / .."
                    }
                }
                renamingEntry = nil
            }
            Button("取消", role: .cancel) { renamingEntry = nil }
        }
        .confirmationDialog(actionEntry?.name ?? "", isPresented: Binding(get: { actionEntry != nil }, set: { if !$0 { actionEntry = nil } }),
                            titleVisibility: .visible, presenting: actionEntry) { entry in
            Button("下载并分享 / 保存") {
                startDownload(entry)
            }
            if !session.viewOnly {
                Button("重命名") {
                    renameText = entry.name
                    renamingEntry = entry
                }
                Button("删除", role: .destructive) {
                    deletingEntry = entry
                }
            }
        } message: { entry in
            Text(fmtBytes(entry.size))
        }
        .confirmationDialog("覆盖远端已有文件？", isPresented: $showOverwriteConfirm, titleVisibility: .visible) {
            Button("覆盖并上传", role: .destructive) {
                let urls = pendingUploadURLs
                pendingUploadURLs = []
                overwriteConflictNames = []
                startUpload(urls)
            }
            Button("取消", role: .cancel) {
                pendingUploadURLs = []
                overwriteConflictNames = []
            }
        } message: {
            Text("当前目录已存在同名文件：\(overwriteConflictNames.prefix(3).joined(separator: "、"))\(overwriteConflictNames.count > 3 ? " 等 \(overwriteConflictNames.count) 项" : "")")
        }
        .confirmationDialog("删除远端项目？", isPresented: Binding(get: { deletingEntry != nil }, set: { if !$0 { deletingEntry = nil } }),
                            titleVisibility: .visible, presenting: deletingEntry) { entry in
            Button("删除「\(entry.name)」", role: .destructive) {
                Task { await deleteEntry(entry) }
            }
        } message: { entry in
            Text("此操作会直接删除远端电脑上的「\(entry.name)」，无法撤销。")
        }
        .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { cleanupSharedFile() } })) {
            if let url = shareURL {
                ActivityShareSheet(items: [url]) {
                    cleanupSharedFile()
                }
                .ignoresSafeArea()
            }
        }
    }

    private var rootsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if !homePath.isEmpty {
                    quickRootChip(title: "主目录", icon: "house.fill", path: homePath)
                }
                ForEach(roots) { root in
                    quickRootChip(title: root.name, icon: "externaldrive.fill", path: root.path)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .background(Theme.card.opacity(0.6))
    }

    private func quickRootChip(title: String, icon: String, path: String) -> some View {
        let active = currentPath == path
        return Button {
            Task { await loadDir(path) }
        } label: {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(active ? .white : Theme.sub)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(active ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.cardHi), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var breadcrumbStrip: some View {
        let crumbs = remoteBreadcrumbs(currentPath)
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(crumbs.enumerated()), id: \.offset) { idx, item in
                        if idx > 0 {
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(Theme.faint)
                        }
                        Button {
                            Task { await loadDir(item.path) }
                        } label: {
                            Text(item.label)
                                .font(.caption.weight(idx == crumbs.count - 1 ? .semibold : .regular))
                                .foregroundStyle(idx == crumbs.count - 1 ? Theme.text : Theme.c3)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(idx == crumbs.count - 1 ? Theme.cardHi : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .id(idx)
                    }
                    if loading {
                        ProgressView().controlSize(.mini).tint(Theme.c3).padding(.leading, 6)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
            .onChange(of: currentPath) { _, _ in
                if let last = crumbs.indices.last {
                    proxy.scrollTo(last, anchor: .trailing)
                }
            }
        }
        .overlay(alignment: .bottom) { Divider().opacity(0.3) }
    }

    private func transferBanner(_ tr: TransferProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: tr.direction == .download ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                    .foregroundStyle(Theme.c3)
                Text("\(tr.direction == .download ? "正在下载" : "正在上传") \(tr.name)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Spacer()
                Text("\(fmtBytes(tr.done)) / \(fmtBytes(tr.total)) · \(tr.speedText)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Theme.sub)
                Button("取消") {
                    transferTask?.cancel()
                    transferTask = nil
                    transfer = nil
                }
                .font(.caption2.weight(.bold))
                .foregroundStyle(Theme.bad)
                .buttonStyle(.plain)
            }
            ProgressView(value: tr.fraction)
                .tint(Theme.c3)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.cardHi)
    }

    @ViewBuilder
    private var listContent: some View {
        if loading && entries.isEmpty {
            VStack(spacing: 12) {
                ProgressView().tint(Theme.c3)
                Text("正在读取远端目录…").font(.subheadline).foregroundStyle(Theme.sub)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredEntries.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "folder").font(.largeTitle).foregroundStyle(Theme.faint)
                Text(searchText.isEmpty ? "此目录为空" : "没有匹配的文件")
                    .font(.subheadline).foregroundStyle(Theme.sub)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(filteredEntries) { entry in
                    Button {
                        if entry.isDir {
                            Task { await loadDir(entry.path) }
                        } else {
                            actionEntry = entry
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: iconName(for: entry))
                                .font(.title3)
                                .foregroundStyle(entry.isDir ? Theme.c3 : Theme.sub)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Theme.text)
                                    .lineLimit(1)
                                HStack(spacing: 8) {
                                    if entry.isDir {
                                        Text("文件夹")
                                    } else {
                                        Text(fmtBytes(entry.size))
                                    }
                                    if let m = entry.mtime, m > 0 {
                                        Text(Date(timeIntervalSince1970: TimeInterval(m)).formatted(date: .abbreviated, time: .shortened))
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(Theme.sub)
                            }
                            Spacer()
                            if entry.isDir {
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.faint)
                            } else {
                                Image(systemName: "arrow.down.circle").font(.body).foregroundStyle(Theme.c3)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Theme.card)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if !session.viewOnly {
                            Button(role: .destructive) {
                                deletingEntry = entry
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button {
                                renameText = entry.name
                                renamingEntry = entry
                            } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            .tint(Theme.c2)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .refreshable { await refresh() }
        }
    }

    private func iconName(for entry: RemoteFsEntry) -> String {
        if entry.isDir { return "folder.fill" }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "webp", "heic", "gif", "svg": return "photo"
        case "mp4", "mov", "mkv", "avi", "webm": return "film"
        case "mp3", "wav", "m4a", "flac", "aac": return "music.note"
        case "zip", "tar", "gz", "7z", "rar", "dmg", "ipa": return "doc.zipper"
        case "pdf": return "doc.richtext"
        case "swift", "rs", "ts", "tsx", "js", "py", "go", "json", "md", "txt", "log": return "doc.text"
        default: return "doc"
        }
    }

    // ── RPC Actions ──

    private func bootstrap() async {
        loading = true
        errorText = nil
        do {
            let resp = try await session.fsRequest(["op": "roots"])
            guard resp.str("op") == "roots" else {
                errorText = resp.str("message") ?? "被控端暂不支持远程文件浏览"
                loading = false
                return
            }
            let home = resp.str("home") ?? ""
            let list = (resp["roots"] as? [JSON] ?? []).compactMap(RemoteFsEntry.from)
            homePath = home
            roots = list
            let start = !home.isEmpty ? home : (list.first?.path ?? "")
            if !start.isEmpty {
                await loadDir(start)
            } else {
                loading = false
            }
        } catch {
            errorText = error.localizedDescription
            loading = false
        }
    }

    private func refresh() async {
        if currentPath.isEmpty { await bootstrap() }
        else { await loadDir(currentPath) }
    }

    private func isValidFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
    }

    private func cleanupSharedFile() {
        if let url = shareURL {
            let parent = url.deletingLastPathComponent()
            shareURL = nil
            if parent.lastPathComponent.hasPrefix("airhand-dl-") {
                try? FileManager.default.removeItem(at: parent)
            }
        }
    }

    private func loadDir(_ path: String) async {
        loadSeq += 1
        let seq = loadSeq
        if path != currentPath { searchText = "" }
        loading = true
        errorText = nil
        do {
            let resp = try await session.fsRequest(["op": "list", "path": path])
            guard seq == loadSeq else { return }
            guard resp.str("op") == "list" else {
                errorText = resp.str("message") ?? "无法打开目录"
                loading = false
                return
            }
            currentPath = resp.str("path") ?? path
            entries = (resp["entries"] as? [JSON] ?? []).compactMap(RemoteFsEntry.from)
            loading = false
        } catch {
            guard seq == loadSeq else { return }
            errorText = error.localizedDescription
            loading = false
        }
    }

    private func startDownload(_ entry: RemoteFsEntry) {
        guard transfer == nil else { return }
        transferTask?.cancel()
        transferTask = Task { await downloadFile(entry) }
    }

    private func downloadFile(_ entry: RemoteFsEntry) async {
        guard transfer == nil else { return }
        errorText = nil
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airhand-dl-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let dst = tmpDir.appendingPathComponent(entry.name)
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: dst) else {
            errorText = "无法创建本地缓存文件"
            return
        }
        transfer = TransferProgress(name: entry.name, direction: .download, done: 0, total: entry.size, startedAt: Date())
        defer { try? fh.close() }
        var offset: UInt64 = 0
        let chunkLen: UInt32 = 128 * 1024
        do {
            while true {
                try Task.checkCancellation()
                let resp = try await session.fsRequest([
                    "op": "readChunk",
                    "path": entry.path,
                    "offset": offset,
                    "len": chunkLen,
                ], timeout: 30)
                try Task.checkCancellation()
                guard resp.str("op") == "readChunk" else {
                    throw NSError(domain: "AirhandFS", code: 1, userInfo: [NSLocalizedDescriptionKey: resp.str("message") ?? "下载失败"])
                }
                let b64 = resp.str("dataB64") ?? ""
                let total = (resp["totalSize"] as? NSNumber)?.uint64Value ?? entry.size
                let eof = resp.bool("eof")
                if let chunk = Data(base64Encoded: b64), !chunk.isEmpty {
                    try fh.write(contentsOf: chunk)
                    offset += UInt64(chunk.count)
                }
                transfer = TransferProgress(
                    name: entry.name,
                    direction: .download,
                    done: offset,
                    total: max(total, offset),
                    startedAt: transfer?.startedAt ?? Date()
                )
                if eof || (total > 0 && offset >= total) { break }
            }
            transfer = nil
            transferTask = nil
            shareURL = dst
        } catch is CancellationError {
            transfer = nil
            transferTask = nil
            try? FileManager.default.removeItem(at: tmpDir)
        } catch {
            transfer = nil
            transferTask = nil
            errorText = "下载失败：\(error.localizedDescription)"
            try? FileManager.default.removeItem(at: tmpDir)
        }
    }

    private func exportAndQueuePhotos(_ items: [PhotosPickerItem]) async {
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("airhand-photo-up-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        var urls: [URL] = []
        for (idx, item) in items.enumerated() {
            if let data = try? await item.loadTransferable(type: Data.self) {
                let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                let dst = stagingDir.appendingPathComponent("IMG_\(Int(Date().timeIntervalSince1970))_\(idx + 1).\(ext)")
                if (try? data.write(to: dst)) != nil {
                    urls.append(dst)
                }
            }
        }
        if !urls.isEmpty {
            queueUpload(urls)
        }
    }

    private func queueUpload(_ urls: [URL]) {
        guard !urls.isEmpty, !currentPath.isEmpty, transfer == nil else { return }
        let existing = Set(entries.map(\.name))
        let conflicts = urls.map(\.lastPathComponent).filter { existing.contains($0) }
        if !conflicts.isEmpty {
            pendingUploadURLs = urls
            overwriteConflictNames = conflicts
            showOverwriteConfirm = true
        } else {
            startUpload(urls)
        }
    }

    private func startUpload(_ urls: [URL]) {
        guard !currentPath.isEmpty, transfer == nil else { return }
        transferTask?.cancel()
        transferTask = Task { await uploadFiles(urls) }
    }

    private func uploadFiles(_ urls: [URL]) async {
        guard !currentPath.isEmpty, transfer == nil else { return }
        errorText = nil
        let chunkSize = 128 * 1024
        var cancelled = false
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                try Task.checkCancellation()
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                let total = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                let fh = try FileHandle(forReadingFrom: url)
                defer { try? fh.close() }
                let remoteDst = joinRemotePath(currentPath, url.lastPathComponent)
                let startedAt = Date()
                transfer = TransferProgress(name: url.lastPathComponent, direction: .upload, done: 0, total: total, startedAt: startedAt)
                var offset: UInt64 = 0
                while true {
                    try Task.checkCancellation()
                    let chunk = try fh.read(upToCount: chunkSize) ?? Data()
                    let nextOffset = offset + UInt64(chunk.count)
                    let finish = chunk.isEmpty || nextOffset >= total
                    let resp = try await session.fsRequest([
                        "op": "writeChunk",
                        "path": remoteDst,
                        "offset": offset,
                        "dataB64": chunk.base64EncodedString(),
                        "finish": finish,
                    ], timeout: 30)
                    guard resp.str("op") == "writeAck" else {
                        throw NSError(domain: "AirhandFS", code: 2, userInfo: [NSLocalizedDescriptionKey: resp.str("message") ?? "上传失败"])
                    }
                    offset = nextOffset
                    transfer = TransferProgress(name: url.lastPathComponent, direction: .upload, done: offset, total: max(total, offset), startedAt: startedAt)
                    if finish { break }
                }
            } catch is CancellationError {
                cancelled = true
                break
            } catch {
                errorText = "上传失败：\(error.localizedDescription)"
                break
            }
        }
        // Clean up temporary photo export staging directories if any
        for url in urls {
            let parent = url.deletingLastPathComponent()
            if parent.lastPathComponent.hasPrefix("airhand-photo-up-") {
                try? FileManager.default.removeItem(at: parent)
            }
        }
        transfer = nil
        transferTask = nil
        await refresh()
        if !cancelled && errorText == nil {
            app.show("已上传 \(urls.count) 个文件到远端")
        }
    }

    private func renameEntry(_ entry: RemoteFsEntry, to newName: String) async {
        guard !currentPath.isEmpty, newName != entry.name else { return }
        let target = joinRemotePath(currentPath, newName)
        do {
            let resp = try await session.fsRequest(["op": "rename", "from": entry.path, "to": target])
            if resp.str("op") == "error" {
                errorText = resp.str("message") ?? "重命名失败"
            } else {
                await refresh()
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func createFolder(_ name: String) async {
        guard !currentPath.isEmpty else { return }
        let target = joinRemotePath(currentPath, name)
        do {
            let resp = try await session.fsRequest(["op": "mkdir", "path": target])
            if resp.str("op") == "error" {
                errorText = resp.str("message") ?? "创建文件夹失败"
            } else {
                await refresh()
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func deleteEntry(_ entry: RemoteFsEntry) async {
        deletingEntry = nil
        do {
            let resp = try await session.fsRequest(["op": "remove", "path": entry.path])
            if resp.str("op") == "error" {
                errorText = resp.str("message") ?? "删除失败"
            } else {
                await refresh()
            }
        } catch {
            errorText = error.localizedDescription
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    var onComplete: (() -> Void)? = nil
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in
            onComplete?()
        }
        return vc
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

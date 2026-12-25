import SwiftUI
import Observation

/// 快捷键（控制电脑时）：只存在控制端，按的是 W3C `KeyboardEvent.code`，用现有的按键协议发，被控端不用改。
/// 内置的 `id` 是它的文字键（`combo_copy`），`title` 为空时显示内置的名字（跟着语言变）；自己加的 `id` 以 `custom:` 开头
struct SavedShortcut: Codable, Identifiable, Equatable {
    var id: String
    var title: String?
    var codes: [String]

    /// 一个快捷键最多几个键
    static let maxKeys = 4
    private static let modifiers: Set<String> = ["ControlLeft", "ControlRight", "ShiftLeft", "ShiftRight",
                                                 "AltLeft", "AltRight", "MetaLeft", "MetaRight"]

    /// 自己加的（只有这些能删）
    var isCustom: Bool { id.hasPrefix("custom:") }

    /// 存得下来的：1–4 个键盘上的键
    var isValid: Bool { !codes.isEmpty && codes.count <= Self.maxKeys && codes.allSatisfy(Self.isKey) }

    func label() -> String { title ?? L.t(id) }

    static func custom() -> SavedShortcut { SavedShortcut(id: "custom:\(UUID().uuidString)", title: nil, codes: []) }

    /// 键盘上的键（W3C code 只有字母数字）：鼠标键、滚轮、手柄的按钮（`mouse:left`、`pad:a`）不行
    static func isKey(_ code: String) -> Bool {
        (1...32).contains(code.count) && code.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// 修饰键放在前面：按顺序按下、倒序松开，先选了 C 再选 Ctrl 也是 Ctrl+C
    static func ordered(_ codes: [String]) -> [String] {
        codes.filter { modifiers.contains($0) } + codes.filter { !modifiers.contains($0) }
    }
}

/// 内置的快捷键：按被控端的系统（Mac 的复制是 ⌘C，Windows / Linux 是 Ctrl+C）
enum ShortcutProfiles {
    /// 有快捷键的系统：电脑。手机那边是系统操作（通知栏、截屏……）
    static func supports(_ os: OsKind) -> Bool { os == .mac || os == .windows || os == .linux }

    static func defaults(for os: OsKind) -> [SavedShortcut] {
        let items: [(String, [String])]
        switch os {
        case .mac:
            items = [("combo_copy_mac", ["MetaLeft", "KeyC"]), ("combo_paste_mac", ["MetaLeft", "KeyV"]),
                     ("combo_undo_mac", ["MetaLeft", "KeyZ"]), ("combo_save_mac", ["MetaLeft", "KeyS"]),
                     ("combo_find_mac", ["MetaLeft", "KeyF"]), ("combo_select_all_mac", ["MetaLeft", "KeyA"]),
                     ("combo_palette_mac", ["MetaLeft", "ShiftLeft", "KeyP"]), ("combo_cmd_tab", ["MetaLeft", "Tab"]),
                     ("combo_spotlight", ["MetaLeft", "Space"]), ("combo_mission_control", ["ControlLeft", "ArrowUp"]),
                     ("combo_cmd_w", ["MetaLeft", "KeyW"]), ("combo_cmd_q", ["MetaLeft", "KeyQ"]),
                     ("combo_force_quit", ["MetaLeft", "AltLeft", "Escape"]), ("combo_lock_mac", ["ControlLeft", "MetaLeft", "KeyQ"]),
                     ("combo_screenshot_mac", ["MetaLeft", "ShiftLeft", "Digit5"])]
        case .windows:
            items = [("combo_copy", ["ControlLeft", "KeyC"]), ("combo_paste", ["ControlLeft", "KeyV"]),
                     ("combo_undo", ["ControlLeft", "KeyZ"]), ("combo_save", ["ControlLeft", "KeyS"]),
                     ("combo_find", ["ControlLeft", "KeyF"]), ("combo_select_all", ["ControlLeft", "KeyA"]),
                     ("combo_palette", ["ControlLeft", "ShiftLeft", "KeyP"]), ("combo_alt_tab", ["AltLeft", "Tab"]),
                     ("combo_win", ["MetaLeft"]), ("combo_win_d", ["MetaLeft", "KeyD"]),
                     ("combo_win_e", ["MetaLeft", "KeyE"]), ("combo_win_l", ["MetaLeft", "KeyL"]),
                     ("combo_alt_f4", ["AltLeft", "F4"]), ("combo_task_manager", ["ControlLeft", "ShiftLeft", "Escape"]),
                     ("combo_ctrl_alt_del", ["ControlLeft", "AltLeft", "Delete"]), ("combo_print_screen", ["PrintScreen"])]
        case .linux:
            // 和 Windows 一样，去掉 Linux 上没有对应功能的 Win 系列和任务管理器
            items = [("combo_copy", ["ControlLeft", "KeyC"]), ("combo_paste", ["ControlLeft", "KeyV"]),
                     ("combo_undo", ["ControlLeft", "KeyZ"]), ("combo_save", ["ControlLeft", "KeyS"]),
                     ("combo_find", ["ControlLeft", "KeyF"]), ("combo_select_all", ["ControlLeft", "KeyA"]),
                     ("combo_palette", ["ControlLeft", "ShiftLeft", "KeyP"]), ("combo_alt_tab", ["AltLeft", "Tab"]),
                     ("combo_alt_f4", ["AltLeft", "F4"]), ("combo_ctrl_alt_del", ["ControlLeft", "AltLeft", "Delete"]),
                     ("combo_print_screen", ["PrintScreen"])]
        case .android, .ios, .unknown:
            items = []
        }
        return items.map { SavedShortcut(id: $0.0, title: nil, codes: $0.1) }
    }

    /// 保存过的列表 + 后来新加的内置快捷键：内置的删不掉，保存的列表里没有的就是新版本加的，放在最后；
    /// 新版本去掉了的内置快捷键也不再显示。没保存过（`saved` 为 nil）就是内置的
    static func merge(_ saved: [SavedShortcut]?, for os: OsKind) -> [SavedShortcut] {
        let presets = defaults(for: os)
        guard let saved else { return presets }
        let ids = Set(presets.map(\.id))
        let kept = saved.filter { ($0.isCustom || ids.contains($0.id)) && $0.isValid }
        let have = Set(kept.map(\.id))
        return kept + presets.filter { !have.contains($0.id) }
    }
}

/// 快捷键列表：按被控端的系统分开存（改 Mac 的不影响 Windows 的），只存改过的系统。
/// 菜单的快捷键页和键盘的快捷键面板都看这一份，一处改了另一处跟着变
@Observable final class ShortcutStore {
    static let shared = ShortcutStore()
    private static let file = "shortcuts.json"

    /// 系统（`OsKind.rawValue`）→ 保存的列表
    private(set) var profiles: [String: [SavedShortcut]]

    init() {
        profiles = SharedStore.read(Self.file, as: [String: [SavedShortcut]].self) ?? [:]
    }

    func list(for os: OsKind) -> [SavedShortcut] { ShortcutProfiles.merge(profiles[os.rawValue], for: os) }

    func save(_ items: [SavedShortcut], for os: OsKind) {
        profiles[os.rawValue] = items
        SharedStore.write(Self.file, profiles)
        let snapshot = profiles
        Task { @MainActor in
            AppModel.shared.account.schedulePushMobilePreferences(
                settings: AppModel.shared.settings,
                shortcuts: snapshot
            )
        }
    }

    func hydrateFromCloud(_ cloudProfiles: [String: [SavedShortcut]]) {
        guard !cloudProfiles.isEmpty else { return }
        var changed = false
        for (k, list) in cloudProfiles {
            let valid = list.filter(\.isValid)
            if !valid.isEmpty && profiles[k] != valid {
                profiles[k] = valid
                changed = true
            }
        }
        if changed {
            SharedStore.write(Self.file, profiles)
        }
    }

    /// 改一个；新加的放在最后
    func upsert(_ item: SavedShortcut, for os: OsKind) {
        var items = list(for: os)
        if let i = items.firstIndex(where: { $0.id == item.id }) { items[i] = item } else { items.append(item) }
        save(items, for: os)
    }

    func move(_ index: Int, by offset: Int, for os: OsKind) {
        var items = list(for: os)
        let to = index + offset
        guard items.indices.contains(index), items.indices.contains(to) else { return }
        items.swapAt(index, to)
        save(items, for: os)
    }

    /// 只能删自己加的
    func delete(_ item: SavedShortcut, for os: OsKind) {
        guard item.isCustom else { return }
        save(list(for: os).filter { $0.id != item.id }, for: os)
    }
}

/// 可视化组合快捷键编辑器（UU 远程风格）：上方实时组合预览 + 4 个修饰键开关 + 分类主键网格，3 秒配好任意组合键并自动云同步。
struct ShortcutEditor: View {
    let original: SavedShortcut
    let os: OsKind
    let save: (SavedShortcut) -> Void
    let close: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var codes: [String]
    @State private var category = 0

    private static let modifierOrder = ["ControlLeft", "MetaLeft", "AltLeft", "ShiftLeft"]
    private static let categories: [(String, [String])] = [
        ("字母", (65...90).map { "Key" + String(UnicodeScalar(UInt8($0))) }),
        ("常用", ["Space", "Enter", "Tab", "Escape", "Backspace", "Delete",
                  "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight",
                  "Home", "End", "PageUp", "PageDown", "PrintScreen", "CapsLock"]),
        ("数字", (0...9).map { "Digit\($0)" }),
        ("F1-F12", (1...12).map { "F\($0)" }),
        ("符号", ["Minus", "Equal", "BracketLeft", "BracketRight", "Backslash",
                  "Semicolon", "Quote", "Comma", "Period", "Slash", "Backquote"]),
    ]

    init(shortcut: SavedShortcut, os: OsKind, save: @escaping (SavedShortcut) -> Void,
         close: (() -> Void)? = nil) {
        original = shortcut
        self.os = os
        self.save = save
        self.close = close
        _title = State(initialValue: shortcut.title ?? (shortcut.isCustom ? "" : L.t(shortcut.id)))
        _codes = State(initialValue: SavedShortcut.ordered(shortcut.codes))
    }

    private var name: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func keysLabel(_ list: [String]) -> String {
        list.map { KeyMap.label($0, os: os) }.joined(separator: " + ")
    }

    private func toggleKey(_ code: String) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let prevAuto = keysLabel(codes)
        if let idx = codes.firstIndex(of: code) {
            codes.remove(at: idx)
        } else if codes.count < SavedShortcut.maxKeys {
            codes = SavedShortcut.ordered(codes + [code])
        }
        if name.isEmpty || name == prevAuto {
            title = keysLabel(codes)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // 实时组合预览与名称
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("组合预览").font(.caption.weight(.semibold)).foregroundStyle(Theme.sub)
                            Spacer()
                            Text("\(codes.count)/\(SavedShortcut.maxKeys) 键")
                                .font(.caption2.monospacedDigit()).foregroundStyle(Theme.faint)
                            if !codes.isEmpty {
                                Button("清空") {
                                    codes = []
                                    title = ""
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.bad)
                            }
                        }

                        if codes.isEmpty {
                            Text("请点选下方修饰键与主键（例如 Ctrl + Shift + P）")
                                .font(.subheadline)
                                .foregroundStyle(Theme.sub)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .padding(.horizontal, 12)
                                .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        } else {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(Array(codes.enumerated()), id: \.offset) { idx, c in
                                        if idx > 0 {
                                            Text("+").font(.caption.weight(.bold)).foregroundStyle(Theme.sub)
                                        }
                                        Button { toggleKey(c) } label: {
                                            HStack(spacing: 4) {
                                                Text(KeyMap.label(c, os: os))
                                                    .font(.subheadline.weight(.bold))
                                                Image(systemName: "xmark.circle.fill")
                                                    .font(.caption2)
                                                    .opacity(0.75)
                                            }
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 7)
                                            .background(Theme.c2, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                            }
                            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.c2.opacity(0.45), lineWidth: 1))
                        }

                        TextField("快捷键显示名称（如：命令面板 / 截图）", text: $title)
                            .padding(.horizontal, 12)
                            .frame(height: 42)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(Theme.stroke))
                    }

                    // 第一步：修饰键多选开关
                    VStack(alignment: .leading, spacing: 8) {
                        Text("1. 选择修饰键（可多选，自动排在前面）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.sub)
                        HStack(spacing: 8) {
                            ForEach(Self.modifierOrder, id: \.self) { m in
                                let on = codes.contains(m)
                                Button { toggleKey(m) } label: {
                                    Text(KeyMap.label(m, os: os))
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(.white)
                                        .frame(maxWidth: .infinity, minHeight: 42)
                                        .background(on ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.card),
                                                    in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                                            .stroke(on ? Color.white.opacity(0.3) : Theme.stroke, lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    // 第二步：主键分类点选
                    VStack(alignment: .leading, spacing: 10) {
                        Text("2. 选择主键")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.sub)
                        Picker("按键分类", selection: $category) {
                            ForEach(Array(Self.categories.indices), id: \.self) { i in
                                Text(Self.categories[i].0).tag(i)
                            }
                        }
                        .pickerStyle(.segmented)

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 56), spacing: 8)], spacing: 8) {
                            ForEach(Self.categories[category].1, id: \.self) { k in
                                let on = codes.contains(k)
                                Button { toggleKey(k) } label: {
                                    Text(KeyMap.label(k, os: os))
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.7)
                                        .frame(maxWidth: .infinity, minHeight: 40)
                                        .background(on ? Theme.c2 : Theme.card,
                                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .stroke(on ? Color.white.opacity(0.3) : Theme.stroke, lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(original.codes.isEmpty ? "新建组合快捷键" : "编辑组合快捷键")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L.t("cancel")) { finish() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var item = original
                        let finalName = name.isEmpty ? keysLabel(codes) : name
                        item.title = !original.isCustom && finalName == L.t(original.id) ? nil : finalName
                        item.codes = SavedShortcut.ordered(codes)
                        save(item)
                        finish()
                    }
                    .fontWeight(.semibold)
                    .disabled(codes.isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func finish() {
        if let close { close() } else { dismiss() }
    }
}

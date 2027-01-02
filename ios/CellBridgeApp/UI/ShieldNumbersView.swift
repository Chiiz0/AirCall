import SwiftUI

struct ShieldNumbersView: View {
    let state: BridgeAppState
    @State private var adding: ShieldNumberKind?

    var body: some View {
        List {
            ForEach(ShieldNumberKind.allCases) { kind in
                let numbers = kind.entries(in: state.callShieldPolicy)
                Section(kind.rawValue) {
                    if numbers.isEmpty {
                        Button { adding = kind } label: {
                            Label("添加\(kind.rawValue)\(kind == .prefix ? "" : "号码")", systemImage: "plus.circle")
                        }
                    } else {
                        ForEach(numbers, id: \.self) { value in
                            ShieldNumberRow(state: state, kind: kind, value: value)
                        }
                    }
                }
            }
        }
        .navigationTitle("号码名单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("添加号码", systemImage: "plus") { adding = .allow }
                    .accessibilityIdentifier("shield.numbers.add")
            }
        }
        .sheet(item: $adding) { kind in
            ShieldNumberEditor(state: state, kind: kind)
        }
    }
}

private struct ShieldNumberRow: View {
    let state: BridgeAppState
    let kind: ShieldNumberKind
    let value: String
    @State private var removing = false

    private var displayValue: String {
        kind == .prefix && !value.hasSuffix("*") ? value + "*" : value
    }

    var body: some View {
        HStack(spacing: 12) {
            Group {
                switch kind {
                case .allow: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .block: Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                case .prefix: Image(systemName: "number.square.fill").foregroundStyle(.orange)
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                if kind != .prefix, let name = state.displayName(for: value) {
                    Text(name)
                    Text(value).font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Text(displayValue)
                }
            }
            .monospacedDigit()
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .swipeActions(allowsFullSwipe: false) { removeButton }
        .contextMenu {
            Button("复制", systemImage: "doc.on.doc") { UIPasteboard.general.string = value }
            removeButton
        }
        .alert("从\(kind.rawValue)中移除 \(displayValue)？", isPresented: $removing) {
            Button("移除", role: .destructive) {
                switch kind {
                case .allow: state.removeFromWhitelist(value)
                case .block: state.removeFromBlacklist(value)
                case .prefix: state.removeBlockedPrefix(value)
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var removeButton: some View {
        Button("移除", systemImage: "trash", role: .destructive) { removing = true }
    }
}

private struct ShieldNumberEditor: View {
    let state: BridgeAppState
    @State var kind: ShieldNumberKind
    @State private var input = ""
    @State private var pickingContact = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var editing: Bool

    private var picker: some View {
        Picker("类型", selection: $kind) {
            ForEach(ShieldNumberKind.allCases) { Text($0.rawValue).tag($0) }
        }
        .accessibilityIdentifier("shield.numbers.type")
    }

    var body: some View {
        let policy = state.callShieldPolicy
        let value = kind.parse(input)
        let duplicate = value.map { kind.contains($0, in: policy) } ?? false
        let other: ShieldNumberKind = kind == .allow ? .block : .allow
        let moving = kind != .prefix && (value.map { other.contains($0, in: policy) } ?? false)

        NavigationStack {
            Form {
                Section {
                    if typeSize.isAccessibilitySize {
                        picker.pickerStyle(.menu)
                    } else {
                        picker.pickerStyle(.segmented)
                    }
                    TextField(kind == .prefix ? "号段，如 952 或 +852" : "电话号码", text: $input)
                        .keyboardType(.phonePad)
                        .textContentType(.telephoneNumber)
                        .focused($editing)
                        .accessibilityIdentifier("shield.numbers.input")
                    if kind != .prefix {
                        Button("从通讯录选择", systemImage: "person.crop.circle.badge.plus") {
                            editing = false
                            pickingContact = true
                        }
                        .accessibilityIdentifier("shield.numbers.contacts")
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if !input.isEmpty && value == nil {
                            Text(kind == .prefix ? "请输入数字号段，+ 只能放在开头，* 只能放在末尾。" : "请输入一个有效的电话号码。")
                                .foregroundStyle(.red)
                        } else if duplicate {
                            Text("已在\(kind.rawValue)中，无需重复添加。")
                        } else if moving {
                            Text("此号码将从\(other.rawValue)移到\(kind.rawValue)。")
                        } else {
                            switch kind {
                            case .allow: Text("优先放行此号码的来电。")
                            case .block: Text("在开启拦截的 SIM 卡上拒接此号码。")
                            case .prefix: Text("匹配以该号段开头的来电，末尾的 * 可以省略。")
                            }
                        }
                        if kind != .allow && policy.enabled != true && !duplicate {
                            Text("添加后将同时开启骚扰拦截。").foregroundStyle(.orange)
                        }
                    }
                }
            }
            .navigationTitle(kind == .prefix ? "添加号段" : "添加号码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.accessibilityIdentifier("shield.numbers.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(moving ? "移到\(kind.rawValue)" : "添加") {
                        guard let value, !duplicate else { return }
                        switch kind {
                        case .allow: state.addToWhitelist(value)
                        case .block: state.addToBlacklist(value)
                        case .prefix: state.addBlockedPrefix(value)
                        }
                        dismiss()
                    }
                    .disabled(value == nil || duplicate)
                    .accessibilityIdentifier("shield.numbers.save")
                }
            }
            .task { editing = true }
            .sheet(isPresented: $pickingContact) {
                SystemContactPhonePicker { input = $0 }
            }
        }
    }
}

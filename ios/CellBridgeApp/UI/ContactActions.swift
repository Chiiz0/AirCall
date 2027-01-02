import ContactsUI
import SwiftUI

struct ContactRequest: Identifiable {
    enum Kind: Equatable { case create, append, card([String]) }
    let id = UUID()
    let kind: Kind
    let number: String

    static func view(_ number: String) -> Self {
        let ids = ContactResolver.shared.contactIdentifiers(for: number)
        return Self(kind: .card(ids), number: number)
    }
}

/// Capture the original number when the menu opens. Neither a reordered call
/// history nor a contact refresh should retarget an open editor.
struct ContactMenuActions: View {
    let number: String
    let known: Bool
    @Binding var request: ContactRequest?

    var body: some View {
        Section {
            if !known, let valid = SMSRouting.recipient(number) {
                Button("新建联系人", systemImage: "person.crop.circle.badge.plus") {
                    request = ContactRequest(kind: .create, number: valid)
                }
                Button("添加到现有联系人", systemImage: "person.2") {
                    request = ContactRequest(kind: .append, number: valid)
                }
            }
            Button("复制号码", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = number
            }
        } header: {
            if known { Text(verbatim: PhoneNumberDisplay.grouped(number)) }
        }
    }
}

private struct ContactSelection: Sendable {
    let identifier: String
    let name: String
    let number: String

    enum Result { case saved, duplicate, unavailable, failed }

    // Only fetch the phone list on the selected record, after confirmation.
    // The picker can return a snapshot even without write access to this contact.
    func append() -> Result {
        let store = CNContactStore()
        do {
            let current = try store.unifiedContact(withIdentifier: identifier,
                                                   keysToFetch: [CNContactPhoneNumbersKey as CNKeyDescriptor])
            guard !current.phoneNumbers.contains(where: {
                PhoneNumberDisplay.matchesForContact($0.value.stringValue, number)
            }) else { return .duplicate }
            guard let edit = current.mutableCopy() as? CNMutableContact else { return .failed }
            edit.phoneNumbers.append(.init(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: number)))
            let save = CNSaveRequest()
            save.update(edit)
            try store.execute(save)
            return .saved
        } catch {
            return CNContactStore.authorizationStatus(for: .contacts) == .authorized ? .failed : .unavailable
        }
    }
}

struct ContactActionPresenter: ViewModifier {
    let state: BridgeAppState
    @Binding var request: ContactRequest?
    let perform: (ContactGatewayAction) -> Void
    @State private var pending: ContactGatewayAction?
    @State private var selection: ContactSelection?
    @State private var confirm = false
    @State private var notice: ContactSelection.Result?
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content
            .sheet(item: $request, onDismiss: {
                confirm = selection != nil
                guard let action = pending else { return }
                pending = nil
                perform(action)
            }) { action in
                switch CNContactStore.authorizationStatus(for: .contacts) {
                case .denied, .restricted:
                    ContentUnavailableView {
                        Label("无法访问通讯录", systemImage: "person.crop.circle.badge.exclamationmark")
                    } description: {
                        Text("请在设置中允许 AirCall 访问通讯录。")
                    } actions: {
                        Button("打开设置") { openSettings() }
                        Button("取消") { request = nil }
                    }
                    .presentationDetents([.medium])
                default:
                    if case .card(let ids) = action.kind {
                        ContactCard(state: state, action: action, identifiers: ids) { choice in
                            guard pending == nil else { return }
                            pending = choice
                            request = nil
                        }
                    } else {
                        ContactController(action: action) { picked in
                            selection = picked
                            // The picker dismisses itself. A second dismissal can close
                            // the recent calls sheet underneath it.
                            if action.kind == .create { request = nil }
                        }
                        .ignoresSafeArea()
                        .interactiveDismissDisabled(action.kind == .create)
                    }
                }
            }
            .alert("添加到现有联系人？", isPresented: $confirm, presenting: selection) { picked in
                Button("添加") {
                    selection = nil
                    Task {
                        let result = await Task.detached(priority: .userInitiated) {
                            let result = picked.append()
                            if result == .saved || result == .duplicate { ContactResolver.shared.reloadIndexNow() }
                            return result
                        }.value
                        if result != .saved { notice = result }
                    }
                }
                Button("取消", role: .cancel) { selection = nil }
            } message: { picked in
                Text("将 \(PhoneNumberDisplay.grouped(picked.number)) 添加到“\(picked.name)”，保留原有号码。")
            }
            .alert(notice == .duplicate ? "该联系人已有此号码" : "未能添加号码",
                   isPresented: .init(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                if notice == .unavailable { Button("打开设置") { openSettings() } }
                Button("好", role: .cancel) {}
            } message: {
                if notice == .unavailable {
                    Text("请在设置中允许 AirCall 访问所选联系人。")
                } else if notice == .failed {
                    Text("请检查联系人是否仍然存在并允许编辑。")
                }
            }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }
}

private struct ContactCard: View {
    let state: BridgeAppState
    let action: ContactRequest
    let identifiers: [String]
    let choose: (ContactGatewayAction) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var matches: [CNContact]?
    @State private var selected: CNContact?
    @State private var editing = false

    var body: some View {
        ZStack {
            if let selected {
                GatewayContactView(state: state, contact: selected, originalNumber: action.number,
                                   edit: { editing = true }, choose: choose)
                    .sheet(isPresented: $editing, onDismiss: refreshSelection) {
                        ContactController(action: action, existing: selected) { _ in editing = false }
                            .ignoresSafeArea()
                    }
            } else if let matches, !matches.isEmpty {
                NavigationStack {
                    List(matches, id: \.identifier) { contact in
                        let name = CNContactFormatter.string(from: contact, style: .fullName) ?? "联系人"
                        Button {
                            selected = contact
                        } label: {
                            HStack(spacing: 12) {
                                ContactAvatar(name: name, size: 40)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(name).font(.headline)
                                    if !contact.organizationName.isEmpty && contact.organizationName != name {
                                        Text(contact.organizationName).font(.subheadline).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.bold()).foregroundStyle(.tertiary).accessibilityHidden(true)
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .navigationTitle("选择联系人")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("取消") { dismiss() } }
                }
            } else if matches != nil {
                ContentUnavailableView {
                    Label("未找到联系人", systemImage: "person.crop.circle.badge.questionmark")
                } description: {
                    Text("号码可能已更改，或 AirCall 无法访问这位联系人。")
                } actions: {
                    Button("关闭") { dismiss() }
                }
            } else {
                ProgressView("正在读取联系人")
            }
        }
        .task {
            guard matches == nil else { return }
            let found = await ContactSnapshot(identifiers, number: action.number).matches
            guard !Task.isCancelled else { return }
            matches = found
            if found.count == 1 { selected = found.first }
        }
        .onDisappear {
            Task.detached(priority: .userInitiated) { ContactResolver.shared.reloadIndexNow() }
        }
    }

    private func refreshSelection() {
        guard let id = selected?.identifier else { return }
        Task {
            let fresh = await ContactSnapshot([id], number: action.number).matches
            guard let contact = fresh.first else { dismiss(); return }
            selected = contact
            Task.detached(priority: .userInitiated) { ContactResolver.shared.reloadIndexNow() }
        }
    }
}

// CNContact.h guarantees thread safety for immutable contacts. Only store results
// cross the actor boundary here, never mutable contacts or the store itself.
private struct ContactSnapshot: @unchecked Sendable {
    let matches: [CNContact]

    init(_ ids: [String], number: String) async {
        guard !ids.isEmpty else { matches = []; return }
        let keys = await Self.contactKeys()
        let predicate = CNContact.predicateForContacts(withIdentifiers: ids)
        let contacts = try? CNContactStore().unifiedContacts(matching: predicate, keysToFetch: keys)
        matches = contacts?.filter { contact in
            contact.phoneNumbers.contains { PhoneNumberDisplay.matchesForContact($0.value.stringValue, number) }
        } ?? []
    }

    @MainActor
    private static func contactKeys() -> sending [any CNKeyDescriptor] {
        [CNContactViewController.descriptorForRequiredKeys(),
         CNContactThumbnailImageDataKey as CNKeyDescriptor]
    }
}

private struct ContactController: UIViewControllerRepresentable {
    let action: ContactRequest
    var existing: CNContact?
    let finish: (ContactSelection?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> UIViewController {
        if let existing {
            let card = CNContactViewController(for: existing)
            card.contactStore = CNContactStore()
            card.delegate = context.coordinator
            card.allowsEditing = true
            card.allowsActions = false
            // Keep any read-only fallback free of tappable phone properties.
            // ContactsUI still presents all fields while editing.
            card.displayedPropertyKeys = []
            card.navigationItem.leftBarButtonItem = UIBarButtonItem(
                barButtonSystemItem: .close, target: context.coordinator, action: #selector(Coordinator.close)
            )
            let navigation = UINavigationController(rootViewController: card)
            card.loadViewIfNeeded()
            card.setEditing(true, animated: false)
            return navigation
        }
        if action.kind == .create {
            let draft = CNMutableContact()
            draft.phoneNumbers = [.init(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: action.number))]
            let editor = CNContactViewController(forNewContact: draft)
            editor.contactStore = CNContactStore()
            editor.delegate = context.coordinator
            return UINavigationController(rootViewController: editor)
        }
        let picker = CNContactPickerViewController()
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, @preconcurrency CNContactViewControllerDelegate, @preconcurrency CNContactPickerDelegate {
        let parent: ContactController

        init(parent: ContactController) { self.parent = parent }

        @objc func close() { parent.finish(nil) }

        // Never delegate communication to a system phone or message handler.
        func contactViewController(_ viewController: CNContactViewController,
                                   shouldPerformDefaultActionFor property: CNContactProperty) -> Bool {
            false
        }

        func contactViewController(_ viewController: CNContactViewController, didCompleteWith contact: CNContact?) {
            parent.finish(nil)
            if parent.action.kind == .create, contact != nil {
                Task.detached(priority: .userInitiated) { ContactResolver.shared.reloadIndexNow() }
            }
        }

        func contactPickerDidCancel(_ picker: CNContactPickerViewController) {
            parent.finish(nil)
        }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            let name = CNContactFormatter.string(from: contact, style: .fullName) ?? "所选联系人"
            parent.finish(ContactSelection(identifier: contact.identifier, name: name, number: parent.action.number))
        }
    }
}

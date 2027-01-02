import ContactsUI
import SwiftUI

struct ContactRequest: Identifiable {
    enum Kind { case create, append }
    let id = UUID()
    let kind: Kind
    let number: String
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
    @Binding var request: ContactRequest?
    @State private var selection: ContactSelection?
    @State private var confirm = false
    @State private var notice: ContactSelection.Result?
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content
            .sheet(item: $request, onDismiss: { confirm = selection != nil }) { action in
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

private struct ContactController: UIViewControllerRepresentable {
    let action: ContactRequest
    let finish: (ContactSelection?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> UIViewController {
        switch action.kind {
        case .create:
            let draft = CNMutableContact()
            draft.phoneNumbers = [.init(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: action.number))]
            let editor = CNContactViewController(forNewContact: draft)
            editor.contactStore = CNContactStore()
            editor.delegate = context.coordinator
            return UINavigationController(rootViewController: editor)
        case .append:
            let picker = CNContactPickerViewController()
            picker.delegate = context.coordinator
            return picker
        }
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, @preconcurrency CNContactViewControllerDelegate, @preconcurrency CNContactPickerDelegate {
        let parent: ContactController

        init(parent: ContactController) { self.parent = parent }

        func contactViewController(_ viewController: CNContactViewController, didCompleteWith contact: CNContact?) {
            parent.finish(nil)
            if contact != nil {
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

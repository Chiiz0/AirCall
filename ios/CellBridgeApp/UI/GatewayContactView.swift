import Contacts
import SwiftUI

/// ContactsUI owns editing. AirCall owns every communication action on this card.
struct GatewayContactView: View {
    let state: BridgeAppState
    let contact: CNContact
    let originalNumber: String
    let edit: () -> Void
    let choose: (ContactGatewayAction) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedPhoneID: String?
    @State private var picker: LinePicker?

    private struct LinePicker {
        let purpose: SIMPreferences.Purpose
        let number: String
        let lines: [SMSLine]
        let preferred: Int32?

        var title: String {
            let verb = purpose == .call ? "拨打电话" : "发送短信"
            return "通过网关\(verb)\n\(PhoneNumberDisplay.grouped(number))"
        }

        func label(_ line: SMSLine) -> String {
            let name = line.pickerName == "卡\(line.slot)" ? "" : " · \(line.pickerName)"
            let last = preferred == line.id ? "（上次使用）" : ""
            return "卡 \(line.slot)\(name)\(last)"
        }
    }

    private var selectedPhone: CNLabeledValue<CNPhoneNumber>? {
        if let id = selectedPhoneID {
            return contact.phoneNumbers.first { $0.identifier == id }
        }
        return contact.phoneNumbers.first {
            PhoneNumberDisplay.matchesForContact($0.value.stringValue, originalNumber)
        }
    }

    private var number: String? {
        selectedPhone.flatMap { SMSRouting.recipient($0.value.stringValue) }
    }

    private var lines: [SMSLine] { SMSRouting.lines(state.sims) }

    private var notice: String? {
        if state.isDemoMode { return "演示模式无法使用网关" }
        if !state.canControlGateway { return "网关未连接" }
        if lines.isEmpty { return "等待网关同步 SIM 卡" }
        if number == nil { return "请选择有效的电话号码" }
        return nil
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    identity
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                }
                Section {
                    ForEach(Array(contact.phoneNumbers.enumerated()), id: \.element.identifier) { index, phone in
                        phoneRow(phone, index: index)
                    }
                } footer: {
                    if let notice {
                        Text(notice)
                    } else if state.activeCall != nil {
                        Text("通话中，可发送短信")
                    }
                }
                if !contact.emailAddresses.isEmpty {
                    Section {
                        ForEach(contact.emailAddresses, id: \.identifier) { email in
                            field(email.label, fallback: "电子邮件", value: email.value as String)
                        }
                    }
                }
                if !contact.postalAddresses.isEmpty {
                    Section {
                        ForEach(contact.postalAddresses, id: \.identifier) { address in
                            field(address.label, fallback: "地址", value: CNPostalAddressFormatter.string(
                                from: address.value, style: .mailingAddress
                            ))
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background {
                LinearGradient(colors: [Color.indigo.opacity(0.19), Color.clear],
                               startPoint: .top, endPoint: .center)
                    .background(Color(.systemGroupedBackground))
                    .ignoresSafeArea()
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) { Button("编辑", action: edit) }
            }
            .confirmationDialog(picker?.title ?? "", isPresented: Binding(
                get: { picker != nil }, set: { if !$0 { picker = nil } }
            ), titleVisibility: .visible, presenting: picker) { choice in
                ForEach(choice.lines) { line in
                    if let route = ContactGatewayAction(choice.purpose, number: choice.number, line: line) {
                        let enabled = route.isAvailable(in: state.sims)
                        Button(choice.label(line) + (enabled ? "" : " · 无服务")) { choose(route) }
                            .disabled(!enabled || !state.canControlGateway)
                    }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var identity: some View {
        let name = CNContactFormatter.string(from: contact, style: .fullName) ?? "联系人"
        let subtitle = [contact.jobTitle, contact.organizationName]
            .filter { !$0.isEmpty && $0 != name }.joined(separator: " · ")
        return VStack(spacing: 6) {
            if let data = contact.thumbnailImageData, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: 96, height: 96).clipShape(Circle())
            } else {
                Circle()
                    .fill(LinearGradient(colors: [.init(red: 0.61, green: 0.72, blue: 0.88), .indigo],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: 96, height: 96)
                    .overlay {
                        Text(String(name.prefix(1)).uppercased())
                            .font(.system(size: 44, weight: .medium)).foregroundStyle(.white)
                    }
                    .accessibilityHidden(true)
            }
            Text(verbatim: name).font(.title.bold()).padding(.top, 6)
            if !subtitle.isEmpty {
                Text(verbatim: subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                shortcut(.sms, title: "短信", icon: "message.fill")
                shortcut(.call, title: "电话", icon: "phone.fill")
            }
            .padding(.top, 14)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private func shortcut(_ purpose: SIMPreferences.Purpose, title: String, icon: String) -> some View {
        Button {
            guard let number else { return }
            let preferred = state.simPreferences.lastUsedID(for: purpose)
            picker = LinePicker(purpose: purpose, number: number, lines: lines, preferred: preferred)
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.title2)
                Text(title).font(.subheadline.weight(.medium))
            }
            .frame(maxWidth: .infinity, minHeight: 70)
            .foregroundStyle(Color.accentColor)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(notice != nil || (purpose == .call && state.activeCall != nil))
        .accessibilityLabel(title)
        .accessibilityHint("选择网关 SIM 卡")
        .accessibilityIdentifier(purpose == .call ? "contact.call" : "contact.sms")
    }

    private func phoneRow(_ phone: CNLabeledValue<CNPhoneNumber>, index: Int) -> some View {
        let value = phone.value.stringValue
        let normalized = SMSRouting.recipient(value)
        let selected = phone.identifier == selectedPhone?.identifier
        return Button {
            selectedPhoneID = phone.identifier
        } label: {
            HStack {
                field(phone.label, fallback: "电话", value: normalized.map(PhoneNumberDisplay.grouped) ?? value)
                Spacer()
                if selected {
                    Image(systemName: "checkmark").font(.body.bold()).foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(normalized == nil)
        .accessibilityIdentifier("contact.phone.\(index)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint("选择此号码用于电话和短信")
        .contextMenu {
            Button("复制号码", systemImage: "doc.on.doc") { UIPasteboard.general.string = normalized ?? value }
        }
    }

    private func field(_ label: String?, fallback: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.map { CNLabeledValue<NSString>.localizedString(forLabel: $0) } ?? fallback)
                .font(.subheadline).foregroundStyle(.secondary)
            Text(verbatim: value).font(.body)
        }
        .padding(.vertical, 3)
    }
}

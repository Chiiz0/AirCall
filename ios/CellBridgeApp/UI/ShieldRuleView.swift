import SwiftUI

struct ShieldRuleView: View {
    let state: BridgeAppState
    let slot: Int32

    private var line: ShieldLine { ShieldLine(slot: slot, sims: state.sims) }
    private var rule: SimShieldRuleWire { line.rule(in: state.callShieldPolicy) }

    var body: some View {
        let rule = self.rule
        let limited = rule.enabled != true || rule.block_all_incoming == true
        Form {
            Section {
                Toggle(isOn: setting(\.enabled)) {
                    HStack {
                        SIMSlotBadge(slot: Int(slot + 1))
                        Text("本卡拦截")
                    }
                }
                .accessibilityIdentifier("shield.rule.enabled")
                Toggle("拦截全部来电", isOn: setting(\.block_all_incoming))
                    .tint(.orange)
                    .disabled(rule.enabled != true)
                    .accessibilityIdentifier("shield.rule.all")
            } footer: {
                if state.callShieldPolicy.enabled != true {
                    Text("总开关已关闭。这里的设置会在开启骚扰拦截后生效。")
                } else if rule.enabled != true {
                    Text("本卡已关闭拦截，其他卡的设置不受影响。")
                } else {
                    Text("拦截全部来电时，白名单号码仍可打入，短信接收不受影响。")
                }
            }

            Section {
                Toggle("营销电话", isOn: setting(\.block_marketing))
                    .accessibilityIdentifier("shield.rule.marketing")
                Toggle("虚拟运营商号码", isOn: setting(\.block_virtual_operators))
                Toggle("陌生号码", isOn: setting(\.block_strangers))
            } header: {
                Text("非通讯录来电")
            } footer: {
                Text("营销电话包括 400、800、1010 和部分 95 号码。开启「陌生号码」后，所有不在通讯录和白名单中的普通号码都会被拦截。")
            }
            .disabled(limited)

            Section {
                Toggle("境外来电", isOn: setting(\.block_international))
                Toggle("隐藏或未知号码", isOn: setting(\.block_anonymous))
            } footer: {
                Text("境外来电按国际区号识别。使用境外 SIM 卡时请谨慎开启。")
            }
            .disabled(limited)

            Section {
                Toggle("定时拦截", isOn: setting(\.quiet_hours_enabled))
                    .accessibilityIdentifier("shield.rule.schedule")
                if rule.quiet_hours_enabled == true {
                    timePicker("开始", \.quiet_start_minute)
                    timePicker("结束", \.quiet_end_minute)
                }
            } footer: {
                if rule.quiet_hours_enabled == true {
                    if (rule.quiet_start_minute ?? 0) == (rule.quiet_end_minute ?? 0) {
                        Text("开始和结束时间相同，定时拦截不会生效。").foregroundStyle(.orange)
                    } else {
                        Text("时段可以跨过午夜。通讯录来电也会被拦截，白名单号码仍可打入。")
                    }
                }
            }
            .disabled(limited)

            Section {
                Toggle("允许重复来电", isOn: setting(\.allow_repeated_calls))
            } footer: {
                Text("同一号码在 3 分钟内再次来电时放行。黑名单、隐藏号码和全部拦截规则仍然有效。")
            }
            .disabled(limited)
        }
        .navigationTitle(line.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func setting(_ key: WritableKeyPath<SimShieldRuleWire, Bool?>) -> Binding<Bool> {
        Binding(
            get: { rule[keyPath: key] == true },
            set: { value in
                state.updateCallShieldPolicy { policy in
                    line.update(&policy) { $0[keyPath: key] = value }
                }
            }
        )
    }

    private func timePicker(_ title: String, _ key: WritableKeyPath<SimShieldRuleWire, Int32?>) -> some View {
        DatePicker(title, selection: Binding(
            get: { SimShieldRuleWire.time(rule[keyPath: key]) },
            set: { date in
                state.updateCallShieldPolicy { policy in
                    line.update(&policy) { $0[keyPath: key] = SimShieldRuleWire.minute(date) }
                }
            }
        ), displayedComponents: .hourAndMinute)
        .environment(\.timeZone, .gmt) // These are wall-clock minutes, independent of the iPhone's zone.
    }
}

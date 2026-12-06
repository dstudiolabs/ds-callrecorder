// Интерфейс: панель строки меню, свои настройки в «Основное», последний шаг мастера.
import AppKit
import SwiftUI

// MARK: панель

struct CallsPanel: View {
    @ObservedObject var c: CallsController
    @ObservedObject var perms: PermissionCenter = Kit.shared.permissions
    @ObservedObject var comps: ComponentManager = Kit.shared.components
    @EnvironmentObject var kit: Kit

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            statusCard
            if c.recording {
                Button { c.end() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "stop.fill").font(.system(size: 12, weight: .bold))
                        Text(L("panel.stop")).font(.system(size: 13, weight: .bold))
                    }
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .foregroundStyle(.white)
                    .background(RoundedRectangle(cornerRadius: DS.rSmall).fill(DS.red))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            } else {
                PrimaryButton(title: L("panel.start"), symbol: "record.circle", wide: true) { c.begin(manual: true) }
            }
            HStack(spacing: 10) {
                Image(systemName: "phone.arrow.down.left").font(.system(size: 13, weight: .semibold)).foregroundStyle(DS.accentInk).frame(width: 20)
                Text(L("set.auto")).font(.system(size: 13, weight: .medium)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                KitToggle(isOn: Binding(get: { c.auto }, set: { c.auto = $0 }))
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: DS.r).fill(DS.card))
            .overlay(RoundedRectangle(cornerRadius: DS.r).strokeBorder(DS.line, lineWidth: 1))
            warnings
            recent
        }
    }

    // что происходит сейчас
    var statusCard: some View {
        let (symbol, color, title, sub): (String, Color, String, String) = {
            if c.recording { return ("record.circle.fill", DS.red, L(c.manual ? "st.manual" : "st.rec", fmtClock(c.elapsed)), L("st.rec.sub")) }
            if c.processing > 0 { return ("waveform", DS.blue, L("st.proc"), L(c.transcribe && c.activeModel != nil ? "st.proc.sub" : "st.proc.sub2")) }
            if !c.auto { return ("phone.down.fill", DS.dim, L("st.off"), L("st.off.sub")) }
            if !c.telegramRunning { return ("phone.fill", DS.orange, L("st.notg"), L("st.notg.sub")) }
            return ("phone.fill", DS.accentInk, L("st.wait"), L("st.wait.sub"))
        }()
        return HStack(spacing: 12) {
            ZStack {
                Circle().fill(color.opacity(0.14)).frame(width: 44, height: 44)
                Image(systemName: symbol).font(.system(size: 19, weight: .semibold)).foregroundStyle(color)
                    .symbolEffect(.pulse, isActive: c.recording || c.processing > 0)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 15, weight: .bold)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                Text(sub).font(DS.small).foregroundStyle(DS.dim).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: DS.r).fill(c.recording ? DS.red.opacity(0.08) : DS.card))
        .overlay(RoundedRectangle(cornerRadius: DS.r).strokeBorder(c.recording ? DS.red.opacity(0.45) : DS.line, lineWidth: c.recording ? 1.5 : 1))
        .animation(.easeOut(duration: 0.2), value: c.recording)
    }

    @ViewBuilder var warnings: some View {
        if !perms.isGranted("microphone") || !perms.isGranted("audio") {
            WarnRow(text: L(!perms.isGranted("microphone") ? "warn.mic" : "warn.audio"), button: L("warn.fix")) {
                (NSApp.delegate as? KitMenuBarOwner)?.menuBar?.hide(); kit.showSettings("permissions")
            }
        }
        if c.transcribe && c.activeModel == nil {
            WarnRow(text: L("warn.nomodel"), button: L("warn.install"), color: DS.blue, symbol: "text.bubble") {
                (NSApp.delegate as? KitMenuBarOwner)?.menuBar?.hide(); kit.showSettings("components")
            }
        }
        if let n = c.lastNote, !c.recording {
            Notice(text: n, symbol: "exclamationmark.triangle.fill", color: DS.orange)
        }
    }

    var recent: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L("panel.recent").uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(DS.faint)
                Spacer()
                LinkText(title: L("panel.all"), symbol: "folder") { (NSApp.delegate as? KitMenuBarOwner)?.menuBar?.hide(); c.openFolder() }
            }
            if c.calls.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "tray").font(.system(size: 16)).foregroundStyle(DS.faint)
                    Text(L("panel.empty")).font(DS.small).foregroundStyle(DS.dim).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: DS.r).fill(DS.card))
                .overlay(RoundedRectangle(cornerRadius: DS.r).strokeBorder(DS.line, lineWidth: 1))
            } else {
                VStack(spacing: 0) {
                    let list = Array(c.calls.prefix(4))
                    ForEach(list) { item in
                        CallRow(item: item, c: c)
                        if item.id != list.last?.id { Rectangle().fill(DS.line).frame(height: 1).padding(.leading, 46) }
                    }
                }
                .background(RoundedRectangle(cornerRadius: DS.r).fill(DS.card))
                .overlay(RoundedRectangle(cornerRadius: DS.r).strokeBorder(DS.line, lineWidth: 1))
            }
        }
    }
}

struct WarnRow: View {
    var text: String, button: String
    var color: Color = DS.orange
    var symbol = "exclamationmark.triangle.fill"
    var action: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: symbol).foregroundStyle(color).font(.system(size: 13, weight: .semibold))
                Text(text).font(DS.small).foregroundStyle(DS.text.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            HStack {
                Spacer()
                Button(action: action) {
                    Text(button).font(.system(size: 12, weight: .semibold)).foregroundStyle(color)
                        .padding(.horizontal, 10).frame(minHeight: 24)
                        .background(RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.14)))
                        .fixedSize()
                }.buttonStyle(.plain)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: DS.rSmall).fill(color.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: DS.rSmall).strokeBorder(color.opacity(0.25), lineWidth: 1))
    }
}

/// Одна запись: дата, длительность, есть ли расшифровка; действия значками; удаление — с подтверждением прямо в строке
struct CallRow: View {
    let item: CallItem
    @ObservedObject var c: CallsController
    @State private var hover = false
    var body: some View {
        if c.confirmDelete == item.name {
            HStack(spacing: 8) {
                Text(L("row.delete.ask")).font(DS.small).foregroundStyle(DS.text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                SecondaryButton(title: L("common.cancel")) { c.confirmDelete = nil }
                SecondaryButton(title: L("row.delete.yes"), symbol: "trash", destructive: true) { c.delete(item.name) }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
        } else {
            HStack(spacing: 10) {
                Image(systemName: item.hasTranscript ? "text.bubble.fill" : "waveform")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(item.hasTranscript ? DS.accentInk : DS.dim)
                    .frame(width: 26, height: 26).background(RoundedRectangle(cornerRadius: 7).fill((item.hasTranscript ? DS.accentInk : DS.dim).opacity(0.12)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(fmtShortDate(item.date)).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    Text(subtitle).font(DS.caption).foregroundStyle(DS.faint).lineLimit(1)
                }
                .layoutPriority(1)      // дата важнее пустого места: не обрезать её
                Spacer(minLength: 2)
                HStack(spacing: 2) {
                    if item.ready {
                        if item.hasTranscript { RowIcon(symbol: "doc.text", help: L("row.transcript")) { c.open(item, CallFile.transcript) } }
                        RowIcon(symbol: "play.fill", help: L("row.play")) { c.open(item, CallFile.mix) }
                    }
                    RowIcon(symbol: "folder", help: L("row.reveal")) { c.open(item, nil) }
                    RowIcon(symbol: "trash", help: L("row.delete"), destructive: true) { c.confirmDelete = item.name }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(hover ? DS.cardHover : Color.clear)
            .onHover { hover = $0 }
        }
    }
    var subtitle: String {
        if !item.ready { return L("row.processing") }
        let d = item.seconds.map { fmtDuration(Double($0)) } ?? "…"
        return d
    }
}

struct RowIcon: View {
    var symbol: String, help: String
    var destructive = false
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                .foregroundStyle(destructive ? (hover ? DS.red : DS.faint) : (hover ? DS.text : DS.dim))
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(hover ? (destructive ? DS.red.opacity(0.12) : DS.text.opacity(0.08)) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hover = $0 }
    }
}

// MARK: настройки («Основное»)

struct CallsSettings: View {
    @ObservedObject var c: CallsController
    @ObservedObject var comps: ComponentManager = Kit.shared.components
    @EnvironmentObject var kit: Kit
    var body: some View {
        VStack(alignment: .leading, spacing: DS.s5) {
            SettingsGroup(L("set.group.rec")) {
                ToggleRow(symbol: "phone.arrow.down.left", title: L("set.auto"), detail: L("set.auto.detail"), isOn: Binding(get: { c.auto }, set: { c.auto = $0 }))
                ToggleRow(symbol: "ear", title: L("set.echo"), detail: L("set.echo.detail"), isOn: Binding(get: { c.echo }, set: { c.echo = $0 }))
                ToggleRow(symbol: "wind", title: L("set.denoise"), detail: L("set.denoise.detail"), isOn: Binding(get: { c.denoiseOn }, set: { c.denoiseOn = $0 }))
                SettingsRow("folder", L("set.folder"), detail: folderText, divider: false) {
                    HStack(spacing: 6) {
                        SecondaryButton(title: L("set.folder.show"), symbol: "arrow.up.forward.square") { c.openFolder() }
                        SecondaryButton(title: L("set.folder.change"), symbol: "folder.badge.gearshape") { c.chooseFolder() }
                    }
                }
            }
            SettingsGroup(L("set.group.tr"), footer: L("set.tr.footer")) {
                ToggleRow(symbol: "text.bubble", title: L("set.tr"), detail: L("set.tr.detail"), isOn: Binding(get: { c.transcribe }, set: { c.transcribe = $0 }), divider: c.transcribe)
                if c.transcribe {
                    if c.installedModels.isEmpty {
                        SettingsRow("shippingbox", L("set.model"), detail: L("set.model.none")) {
                            PrimaryButton(title: L("warn.install"), symbol: "arrow.down.circle.fill") { kit.showSettings("components") }
                        }
                    } else {
                        SettingsRow("cpu", L("set.model"), detail: L("set.model.detail")) {
                            if c.installedModels.count == 1 {
                                StatusPill(text: L(c.installedModels[0].title), symbol: "checkmark", kind: .ok)
                            } else {
                                ChoiceButtons(options: c.installedModels.map { ($0.id, L($0.title), "") },
                                              selection: Binding(get: { c.activeModel?.id ?? "" }, set: { c.modelChoice = $0 }))
                            }
                        }
                    }
                    SettingsRow("globe", L("set.lang"), detail: L("set.lang.detail"), divider: false) {
                        Picker("", selection: Binding(get: { c.language }, set: { c.language = $0 })) {
                            Text(L("set.lang.auto")).tag("auto")
                            Divider()
                            ForEach(SPEECH_LANGS, id: \.self) { code in
                                Text((currentLanguage.locale.localizedString(forLanguageCode: code) ?? code).capitalized(with: currentLanguage.locale)).tag(code)
                            }
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                }
            }
        }
    }
    var folderText: String {
        let p = c.folder.path
        let home = NSHomeDirectory()
        return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
    }
}

/// Строка с выключателем: длинное пояснение переносится, выключатель всегда справа (не уходит вниз)
struct ToggleRow: View {
    var symbol: String, title: String, detail: String
    @Binding var isOn: Bool
    var divider = true
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                IconTile(symbol: symbol)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                    Text(detail).font(DS.small).foregroundStyle(DS.dim).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
                KitToggle(isOn: $isOn).fixedSize()
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            if divider { Rectangle().fill(DS.line).frame(height: 1).padding(.leading, 56) }
        }
    }
}

// MARK: мастер — последний шаг

struct CallsFinish: View {
    @ObservedObject var c: CallsController
    @ObservedObject var comps: ComponentManager = Kit.shared.components
    @EnvironmentObject var kit: Kit
    var body: some View {
        VStack(spacing: 14) {
            Text(L("finish.hint")).font(.system(size: 14)).foregroundStyle(DS.dim).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if c.installedModels.isEmpty {
                VStack(spacing: 10) {
                    Text(L("finish.model")).font(DS.small).foregroundStyle(DS.dim).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    PrimaryButton(title: L("finish.model.btn"), symbol: "arrow.down.circle.fill") { kit.close("onboarding"); kit.showSettings("components") }
                }
                .card(padding: 14)
            }
        }
    }
}

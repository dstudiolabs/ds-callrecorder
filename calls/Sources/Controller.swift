// Состояние программы: ждём звонка → пишем → обрабатываем; настройки; список записей.
import AppKit
import SwiftUI

/// Чистая логика «начать/остановить» (её же проверяет самопроверка)
struct CallDetector {
    enum Action: Equatable { case none, start, stop }
    var callSeconds = 0, quietSeconds = 0
    mutating func step(inCall: Bool, recording: Bool, manual: Bool, auto: Bool) -> Action {
        callSeconds = inCall ? callSeconds + 1 : 0
        quietSeconds = inCall ? 0 : quietSeconds + 1
        if !recording, auto, callSeconds >= START_AFTER { return .start }
        if recording, !manual, quietSeconds >= STOP_AFTER { return .stop }
        return .none
    }
}

/// Модели Whisper — от лучшей к самой быстрой (id компонентов)
let MODELS: [(id: String, title: String)] = [("whisper-turbo-full", "model.max"), ("whisper-turbo", "model.accurate"),
                                              ("whisper-small", "model.balanced"), ("whisper-base", "model.fast")]
let VAD_ID = "silero-vad"
/// языки расшифровки (коды whisper); названия — от macOS на языке программы
let SPEECH_LANGS = ["uk", "en", "pl", "de", "it", "es", "pt", "fr", "ru", "kk", "tr", "zh", "ja", "ko", "nl", "id", "vi"]

struct CallItem: Identifiable, Equatable {
    let name: String
    let path: String
    let date: Date
    var seconds: Int?
    let hasTranscript: Bool
    let ready: Bool
    var id: String { name }
}

@MainActor
final class CallsController: ObservableObject {
    let env = ProcessInfo.processInfo.environment
    /// мнимые звонки из файлов (проверки, снимки)
    let fake: Bool
    /// настоящая запись разрешена (в режиме проверки — нет, чтобы не включить микрофон владельца)
    let realAllowed: Bool

    @Published private(set) var recording = false
    @Published private(set) var manual = false
    @Published private(set) var processing = 0
    @Published private(set) var calls: [CallItem] = []
    @Published private(set) var lastNote: String?
    @Published private(set) var tick = 0
    @Published var confirmDelete: String?
    var rec: CallRecorder?
    var detector = CallDetector()
    var lastEcho: [String: Any] = [:]
    var lastResult: [String: Any] = [:]
    var onChange: () -> Void = {}
    private let work = DispatchQueue(label: "process")   // обработка по одной: whisper тяжёлый

    // мнимый звонок: (me, them), когда начался и сколько длится
    var fakeSource: (me: [Float], them: [Float])?
    var fakeStart: Date?
    var fakeLength: Double = 0
    var fakeSpeed: Double = 1
    var fakeTelegram = true

    init() {
        fake = ProcessInfo.processInfo.environment["CALLS_FAKE"] == "1"
        // НЕ через Kit.shared: контроллер создаётся до Kit.start — читаем режим проверки прямо из окружения
        let env = ProcessInfo.processInfo.environment
        realAllowed = env["DSKIT_TEST"] != "1" || env["CALLS_REAL"] == "1"
    }

    var d: UserDefaults { Kit.shared.defaults }
    private func flag(_ k: String, _ def: Bool = true) -> Bool { d.object(forKey: k) as? Bool ?? def }

    // MARK: настройки
    var auto: Bool { get { flag("calls.auto") } set { d.set(newValue, forKey: "calls.auto"); changed() } }
    var echo: Bool { get { flag("calls.echo") } set { d.set(newValue, forKey: "calls.echo"); changed() } }
    var denoiseOn: Bool { get { flag("calls.denoise") } set { d.set(newValue, forKey: "calls.denoise"); changed() } }
    var transcribe: Bool { get { flag("calls.transcribe") } set { d.set(newValue, forKey: "calls.transcribe"); changed() } }
    var modelChoice: String { get { d.string(forKey: "calls.model") ?? "auto" } set { d.set(newValue, forKey: "calls.model"); changed() } }
    var language: String { get { d.string(forKey: "calls.language") ?? "auto" } set { d.set(newValue, forKey: "calls.language"); changed() } }

    /// Папка записей. По умолчанию — «Документы/<Звонки Telegram>» (название — на языке первого запуска и дальше не меняется);
    /// при проверке — внутри профиля.
    var folder: URL {
        get {
            if let p = d.string(forKey: "calls.folder") { return URL(fileURLWithPath: p) }
            let base: URL
            if env["DSKIT_PROFILE"] != nil { base = Kit.shared.supportDir.appendingPathComponent("Calls") }
            else { base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(L("folder.default")) }
            if !Kit.shared.uninstalling { d.set(base.path, forKey: "calls.folder") }
            return base
        }
        set { d.set(newValue.path, forKey: "calls.folder"); reload(); changed() }
    }

    /// для снимков: «как будто моделей нет» (хук fake nomodel 1), файлы не трогаем
    @Published var hideModels = false
    var installedModels: [(id: String, title: String)] { hideModels ? [] : MODELS.filter { Kit.shared.components.state($0.id) == .installed } }
    /// модель для расшифровки: выбранная, если установлена, иначе лучшая из установленных
    var activeModel: (id: String, title: String)? {
        let inst = installedModels
        return inst.first { $0.id == modelChoice } ?? inst.first
    }

    var telegramRunning: Bool {
        if fake { return fakeTelegram }
        return TG_BUNDLES.contains { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
    }

    func inCall() -> Bool {
        if fake {
            guard let s = fakeStart else { return false }
            return Date().timeIntervalSince(s) < fakeLength / fakeSpeed
        }
        return realAllowed && telegramInCall()
    }

    var elapsed: Int { rec.map { Int(Date().timeIntervalSince($0.started)) } ?? 0 }

    var icon: NSImage {
        if recording { return LogoArt.menuIcon(symbol: "record.circle.fill") }
        if processing > 0 { return LogoArt.menuIcon(symbol: "waveform") }
        if !auto { return LogoArt.menuIcon(symbol: "phone.down") }
        return LogoArt.menuIcon()
    }
    var tooltip: String { recording ? L("tip.rec") : auto ? L("tip.auto") : L("tip.off") }

    func changed() { objectWillChange.send(); onChange() }

    // MARK: ход работы

    func start() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        reload()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.step() } }
    }

    func stopAll() { if recording { end() }; work.sync {} }

    func step() {
        switch detector.step(inCall: inCall(), recording: recording, manual: manual, auto: auto) {
        case .start: begin(manual: false)
        case .stop: end()
        case .none: break
        }
        if recording { tick += 1; onChange() }
    }

    func begin(manual m: Bool) {
        guard !recording, !Kit.shared.uninstalling else { return }
        // двойная защита: в режиме проверки настоящий микрофон и звук Telegram не трогаем никогда (кроме CALLS_REAL=1)
        if !fake && (!realAllowed || (env["DSKIT_TEST"] == "1" && env["CALLS_REAL"] != "1")) { lastNote = L("note.testmode"); changed(); return }
        let dir = folder.appendingPathComponent(dirName(Date()))
        let r: CallRecorder = fake ? FakeRecorder(dir: dir, source: fakeStart != nil ? fakeSource : nil, speed: fakeSpeed)
                                   : Recorder(dir: dir, processIDs: telegramProcesses().map { $0.id }, name: Kit.shared.name)
        r.start()
        rec = r
        recording = true
        manual = m
        lastNote = r.problems.isEmpty ? nil : L("note.problems", r.problems.map { L($0) }.joined(separator: "; "))
        if let n = lastNote { notify(Kit.shared.name, n) }
        changed()
    }

    func end() {
        guard let r = rec else { return }
        r.stop()
        rec = nil
        recording = false
        manual = false
        if fake { fakeStart = nil; fakeSource = nil }
        processing += 1
        let opts = options()
        changed()
        work.async {
            let res = processCall(dir: r.dir, opts: opts)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.processing -= 1
                    self.lastEcho = res.echo
                    self.lastResult = ["dir": res.dir.path, "seconds": res.seconds, "deleted": res.deleted, "transcribed": res.transcribed,
                                       "notes": res.notes, "language": res.language, "echo": res.echo]
                    if !res.deleted {
                        let head = L("note.saved", fmtDuration(res.seconds)) + (res.transcribed ? " · " + L("note.transcribed") : "")
                        self.lastNote = res.notes.isEmpty ? nil : res.notes.joined(separator: " ")
                        notify(Kit.shared.name, ([head] + res.notes).joined(separator: ". "))
                    }
                    self.reload()
                    self.changed()
                }
            }
        }
    }

    func options() -> ProcessOptions {
        var o = ProcessOptions()
        o.echo = echo; o.denoise = denoiseOn; o.transcribe = transcribe; o.language = language
        if let m = activeModel, let f = Kit.shared.components.file(for: m.id) { o.model = f.path; o.modelName = L(m.title) }
        o.vad = Kit.shared.components.file(for: VAD_ID)?.path
        return o
    }

    // MARK: записи

    private var durations: [String: Int] {
        get { (d.dictionary(forKey: "calls.durations") as? [String: Int]) ?? [:] }
        set { d.set(newValue, forKey: "calls.durations") }
    }
    private var measuring = Set<String>()
    func cacheDuration(_ name: String, _ sec: Int) { var c = durations; c[name] = sec; durations = c }

    /// Список записей, новые сверху. Длительность — из кэша (файлы могут лежать в iCloud без данных — не блокируем панель)
    func reload() {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") && dirDate($0) != nil }.sorted(by: >)
        let busy = rec?.dir.lastPathComponent
        var out: [CallItem] = []
        let cache = durations
        for n in names where n != busy {
            let path = folder.appendingPathComponent(n).path
            let ready = fm.fileExists(atPath: path + "/" + CallFile.mix)
            out.append(CallItem(name: n, path: path, date: dirDate(n)!, seconds: cache[n],
                                hasTranscript: fm.fileExists(atPath: path + "/" + CallFile.transcript), ready: ready))
            if ready && cache[n] == nil { measureLater(n, path + "/" + CallFile.mix) }
        }
        if out != calls { calls = out }
        let keep = Set(names)
        if cache.keys.contains(where: { !keep.contains($0) }) { durations = cache.filter { keep.contains($0.key) } }
    }

    private func measureLater(_ name: String, _ file: String) {
        guard !measuring.contains(name) else { return }
        measuring.insert(name)
        DispatchQueue.global(qos: .utility).async {
            let sec = Int(audioDuration(file).rounded())
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.measuring.remove(name)
                    guard sec > 0, !Kit.shared.uninstalling else { return }
                    var c = self.durations; c[name] = sec; self.durations = c
                    self.reload()
                }
            }
        }
    }

    func open(_ item: CallItem, _ file: String?) {
        let url = URL(fileURLWithPath: file.map { item.path + "/" + $0 } ?? item.path)
        guard !Kit.shared.isTest else { return }
        if file == nil { NSWorkspace.shared.activateFileViewerSelecting([url]) } else { NSWorkspace.shared.open(url) }
    }

    func openFolder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if !Kit.shared.isTest { NSWorkspace.shared.open(folder) }
    }

    /// В Корзину (можно вернуть); при проверке — сразу удалить (Корзину Mac не трогаем)
    func delete(_ name: String) {
        let url = folder.appendingPathComponent(name)
        if Kit.shared.isTest { try? FileManager.default.removeItem(at: url) } else { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
        confirmDelete = nil
        reload()
    }

    func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.directoryURL = folder
        p.prompt = L("set.folder.choose")
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK, let u = p.url { folder = u }
    }

    // MARK: проверки

    /// мнимый звонок: синтетические голоса (или готовые файлы из папки с me.caf/them.caf). Голоса готовятся в фоне,
    /// «звонок» начинается, когда они готовы.
    func fakeCall(from dir: String?, seconds minLength: Double, speed: Double) {
        fakeSpeed = speed
        let src = dir.map { URL(fileURLWithPath: $0) } ?? Kit.shared.supportDir.appendingPathComponent("test/call-\(Int(minLength))")
        DispatchQueue.global(qos: .userInitiated).async {
            if dir == nil, !FileManager.default.fileExists(atPath: src.appendingPathComponent(CallFile.recThem).path) {
                Synthetic.make(dir: src, echo: true, minLength: minLength)
            }
            let s = FakeRecorder.load(src)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let s else { return }
                    self.fakeSource = s
                    self.fakeLength = Double(max(s.me.count, s.them.count)) / RATE
                    self.fakeStart = Date()
                }
            }
        }
    }

    /// для снимка «обрабатываю»
    func fakeBusy(_ on: Bool) { processing = max(0, processing + (on ? 1 : -1)); changed() }

    func state() -> [String: Any] {
        var s: [String: Any] = [
            "recording": recording, "manual": manual, "processing": processing, "auto": auto, "echo": echo, "denoise": denoiseOn,
            "transcribe": transcribe, "modelChoice": modelChoice, "activeModel": activeModel?.id ?? "", "language": language,
            "folder": folder.path, "calls": calls.map { ["name": $0.name, "seconds": $0.seconds ?? -1, "transcript": $0.hasTranscript, "ready": $0.ready] },
            "fake": fake, "realAllowed": realAllowed, "inCall": inCall(), "telegram": telegramRunning, "note": lastNote ?? "",
            "audioCapture": AudioCaptureAccess.granted, "whisperBundled": FileManager.default.isExecutableFile(atPath: whisperCLI),
        ]
        s["last"] = lastResult
        if let r = rec { s["recDir"] = r.dir.path }
        return s
    }
}

// «Запись звонков» — программа строки меню на DStudioKit: сама записывает звонки Telegram двумя дорожками
// (вы / собеседник), убирает эхо, делает расшифровку «кто что сказал». Всё на этом Mac, без серверов.
// Тяжёлое (модели Whisper) — в «Компонентах»; whisper-cli (whisper.cpp) — внутри программы.
import AppKit
import SwiftUI

let SYMBOL = "phone.fill"
let TAGLINE = "app.tagline"
let FEED = "https://dstudio.com.ua/soft/ds-callrecorder/latest.json"

@main
final class AppDelegate: NSObject, NSApplicationDelegate, KitMenuBarOwner {
    var menuBar: MenuBarController?
    var calls: CallsController!

    static func main() {
        let app = NSApplication.shared
        let name = Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String ?? L("app.name")
        if MainActor.assumeIsolated({ kitHandleCLI(symbol: SYMBOL, name: name, tagline: TAGLINE) }) { return }
        let d = AppDelegate()
        app.delegate = d
        app.run()
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        var cfg = KitConfig(tagline: TAGLINE, symbol: SYMBOL, updateFeed: FEED)
        cfg.features = [("phone.arrow.down.left", "feat.auto"),
                        ("waveform.badge.mic", "feat.tracks"),
                        ("text.bubble", "feat.transcript"),
                        ("lock.shield", "feat.local")]
        cfg.permissions = [.microphone(why: "perm.mic.why"),
                           Permission(id: "audio", title: "perm.audio", why: "perm.audio.why", symbol: "speaker.wave.2.fill",
                                      settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
                                      check: { AudioCaptureAccess.granted },
                                      request: {
                                          AudioCaptureAccess.request { ok in
                                              if !ok { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!) }
                                          }
                                      })]
        cfg.components = Self.components()
        calls = CallsController()
        cfg.generalPane = { [calls] in AnyView(CallsSettings(c: calls!)) }
        cfg.onboardingFinish = { [calls] in AnyView(CallsFinish(c: calls!)) }
        cfg.stateDump = { [calls] in calls!.state() }
        cfg.aboutNote = "about.note"
        Kit.start(cfg)
        calls.start()
        menuBar = MenuBarController(icon: calls.icon, tooltip: self.calls.tooltip) { [calls] in CallsPanel(c: calls!) }
        calls.onChange = { [weak self] in guard let c = self?.calls else { return }; self?.menuBar?.setIcon(c.icon, tooltip: c.tooltip) }
        hooks()
    }

    func applicationWillTerminate(_ n: Notification) { calls?.stopAll() }

    /// Модели Whisper (whisper.cpp, Hugging Face ggerganov/whisper.cpp) и фильтр тишины Silero VAD — размеры и SHA-256 с HF
    static func components() -> [ComponentSpec] {
        let hf = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/"
        var list = [
            ComponentSpec(id: VAD_ID, title: "comp.vad", detail: "comp.vad.detail", symbol: "waveform.path",
                          url: URL(string: "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin")!,
                          sha256: "29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf", size: 885_098,
                          fileName: "ggml-silero-v5.1.2.bin", recommended: true),
            ComponentSpec(id: "whisper-base", title: "model.fast", detail: "comp.base.detail", symbol: "hare.fill",
                          url: URL(string: hf + "ggml-base-q5_1.bin")!,
                          sha256: "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898", size: 59_707_625, fileName: "ggml-base-q5_1.bin"),
            ComponentSpec(id: "whisper-small", title: "model.balanced", detail: "comp.small.detail", symbol: "gauge.with.dots.needle.50percent",
                          url: URL(string: hf + "ggml-small-q5_1.bin")!,
                          sha256: "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb", size: 190_085_487, fileName: "ggml-small-q5_1.bin"),
            ComponentSpec(id: "whisper-turbo", title: "model.accurate", detail: "comp.turbo.detail", symbol: "scope",
                          url: URL(string: hf + "ggml-large-v3-turbo-q5_0.bin")!,
                          sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2", size: 574_041_195,
                          fileName: "ggml-large-v3-turbo-q5_0.bin", recommended: true),
            ComponentSpec(id: "whisper-turbo-full", title: "model.max", detail: "comp.full.detail", symbol: "star.circle.fill",
                          url: URL(string: hf + "ggml-large-v3-turbo.bin")!,
                          sha256: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69", size: 1_624_555_275, fileName: "ggml-large-v3-turbo.bin"),
        ]
        // для проверки ошибок: подменить адрес компонентов (локальный сервер)
        if let base = ProcessInfo.processInfo.environment["DEMO_COMPONENT_BASE"] {
            list = list.map { c in
                ComponentSpec(id: c.id, title: c.title, detail: c.detail, symbol: c.symbol, url: URL(string: base + c.fileName)!,
                              sha256: c.sha256, size: c.size, fileName: c.fileName, recommended: c.recommended)
            }
        }
        return list
    }

    // MARK: тестовые хуки
    //   auto 0|1 · start · stop · set <echo|denoise|transcribe> 0|1 · model <id|auto> · language <код|auto> · reload
    //   fake call [папка|-] [секунды] [скорость] · fake telegram 0|1 · demo calls · delete <имя> · confirm <имя|none>
    //   selftest <файл.json> · reprocess <имя>
    func hooks() {
        let h = Kit.shared.hooks
        let c = calls!
        h.on("auto") { a in c.auto = a.first == "1" }
        h.on("start") { _ in c.begin(manual: true) }
        h.on("stop") { _ in c.end() }
        h.on("set") { a in
            guard a.count >= 2 else { return }
            let v = a[1] == "1"
            switch a[0] { case "echo": c.echo = v; case "denoise": c.denoiseOn = v; case "transcribe": c.transcribe = v; default: break }
        }
        h.on("model") { a in c.modelChoice = a.first ?? "auto" }
        h.on("language") { a in c.language = a.first ?? "auto" }
        h.on("reload") { _ in c.reload() }
        h.on("delete") { a in if !a.isEmpty { c.delete(a.joined(separator: " ")) } }   // имя папки с пробелом
        h.on("confirm") { a in c.confirmDelete = a.first == "none" ? nil : a.first == "first" ? c.calls.first?.name : a.joined(separator: " ") }
        h.on("fake") { a in
            guard c.fake, let k = a.first else { return }
            switch k {
            case "call":
                let dir = a.count > 1 && a[1] != "-" ? a[1] : nil
                c.fakeCall(from: dir, seconds: Double(a.count > 2 ? a[2] : "0") ?? 0, speed: Double(a.count > 3 ? a[3] : "1") ?? 1)
            case "telegram": c.fakeTelegram = a.count > 1 && a[1] == "1"; c.changed()
            case "busy": c.fakeBusy(a.count > 1 && a[1] == "1")
            case "nomodel": c.hideModels = a.count > 1 && a[1] == "1"; c.changed()
            default: break
            }
        }
        h.on("demo") { a in if a.first == "calls" { DemoData.calls(c) } }
        h.on("reprocess") { a in
            guard !a.isEmpty else { return }
            let n = a.joined(separator: " ")
            let opts = c.options()
            DispatchQueue.global().async { _ = reprocessCall(dir: c.folder.appendingPathComponent(n), opts: opts) }
        }
        h.on("selftest") { a in
            let out = a.first ?? NSTemporaryDirectory() + "calls-selftest.json"
            let opts = c.options()
            let dir = Kit.shared.supportDir.appendingPathComponent("selftest")
            DispatchQueue.global(qos: .userInitiated).async { SelfTest.run(out: out, dir: dir, opts: opts) }
        }
    }
}

// MARK: снимки: несколько готовых записей (тихие файлы + расшифровка) в папке профиля

enum DemoData {
    @MainActor
    static func calls(_ c: CallsController) {
        let fm = FileManager.default
        let now = Date()
        let items: [(Double, Double, Bool)] = [(-3600 * 2, 754, true), (-3600 * 26, 1931, true), (-3600 * 50, 42, false), (-3600 * 75, 312, true)]
        for (ago, secs, tr) in items {
            let dir = c.folder.appendingPathComponent(dirName(now.addingTimeInterval(ago)))
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            var n = Int(RATE)      // короткий тихий файл; длительность для списка — сразу в кэш
            encodeMono(dir.appendingPathComponent(CallFile.mix).path, rate: RATE, as: .aac(64000)) { b, cap in
                let k = min(cap, n); for i in 0..<k { b[i] = 0 }; n -= k; return k
            }
            c.cacheDuration(dir.lastPathComponent, Int(secs))
            if tr { try? "# demo\n".write(to: dir.appendingPathComponent(CallFile.transcript), atomically: true, encoding: .utf8) }
        }
        c.reload()
    }
}

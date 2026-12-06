// Запись звонков Telegram двумя дорожками и обработка после звонка (копия CallsCore.swift Помощника DStudio,
// без студийного: нет Homebrew-ffmpeg, Python, имени собеседника через аккаунт владельца и итогов через Claude).
//
// Как работает: раз в секунду смотрим в Core Audio, держит ли Telegram одновременно микрофон и звук — это звонок
// (голосовое сообщение играет звук без микрофона или наоборот, его не пишем).
// Собеседник — только звук процесса Telegram через Core Audio process tap (без музыки и уведомлений других программ),
// вы — сырой микрофон. Без наушников микрофон слышит динамик — после звонка EchoCleaner убирает эхо (эталон — дорожка
// собеседника) и глушит микрофон, когда говорит только собеседник. Затем — громкость, «разговор» одним файлом
// и локальная расшифровка whisper.cpp «вы / собеседник». Ничего не уходит с Mac.
import AppKit
import AVFoundation
import CoreAudio
import Accelerate

let TG_BUNDLES = ["com.tdesktop.Telegram", "ru.keepcoder.Telegram"]
let DIR_DATE = "yyyy-MM-dd HH-mm-ss"   // папка записи: «2026-11-07 10-15-00»
let MIN_SECONDS = 15.0      // короче — не звонок (случайный микрофон), запись удаляем
let START_AFTER = 2         // столько секунд подряд «звонок» — начинаем
let STOP_AFTER = 4          // столько секунд подряд «нет звонка» — останавливаем
let RATE = 48000.0
// имена файлов звонка — постоянные (не зависят от языка программы)
enum CallFile {
    static let me = "me.m4a", them = "them.m4a", mix = "call.m4a", transcript = "transcript.md"
    static let raw = "raw"                         // сырые дорожки без потерь — можно переобработать
    static let rawMe = "raw/me.flac", rawThem = "raw/them.flac", echo = "raw/echo.json"
    static let recMe = "me.caf", recThem = "them.caf"   // пишутся во время звонка
}

/// whisper-cli лежит внутри программы рядом с основным файлом
var whisperCLI: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/whisper-cli").path }

// MARK: Core Audio

func addr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
}

func prop<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ def: T) -> T {
    var a = addr(sel)
    var v = def
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr ? v : def
}

func stringProp(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String {
    var a = addr(sel)
    var s: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &s) == noErr, let v = s else { return "" }
    return v.takeRetainedValue() as String
}

struct AudioProc { let id: AudioObjectID; let pid: pid_t; let bundle: String; let input: Bool; let output: Bool }

func audioProcesses() -> [AudioProc] {
    var a = addr(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    let sys = AudioObjectID(kAudioObjectSystemObject)
    guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.map {
        AudioProc(id: $0, pid: prop($0, kAudioProcessPropertyPID, pid_t(0)), bundle: stringProp($0, kAudioProcessPropertyBundleID),
                  input: prop($0, kAudioProcessPropertyIsRunningInput, UInt32(0)) != 0,
                  output: prop($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) != 0)
    }
}

func telegramProcesses() -> [AudioProc] { audioProcesses().filter { TG_BUNDLES.contains($0.bundle) } }

/// звонок = Telegram одновременно пишет с микрофона и играет звук
func telegramInCall() -> Bool {
    let ps = telegramProcesses()
    return ps.contains { $0.input } && ps.contains { $0.output }
}

// MARK: разрешение «Запись звука других программ» (kTCCServiceAudioCapture)
// Публичного способа узнать статус нет; как в AudioCap (github.com/insidegui/AudioCap) — функции TCC.framework.
// Нет функций — спрашиваем пробным tap (macOS сама покажет окно).
enum AudioCaptureAccess {
    private static let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping (Bool) -> Void) -> Void
    private static let service = "kTCCServiceAudioCapture" as CFString

    /// true — разрешено, false — нет или ещё не спрашивали
    static var granted: Bool {
        guard let h = tcc, let s = dlsym(h, "TCCAccessPreflight") else { return false }
        return unsafeBitCast(s, to: Preflight.self)(service, nil) == 0
    }

    static func request(_ done: @escaping (Bool) -> Void = { _ in }) {
        if let h = tcc, let s = dlsym(h, "TCCAccessRequest") {
            unsafeBitCast(s, to: Request.self)(service, nil) { ok in DispatchQueue.main.async { done(ok) } }
            return
        }
        let desc = CATapDescription(stereoMixdownOfProcesses: telegramProcesses().map { $0.id })
        desc.isPrivate = true
        var t = AudioObjectID(kAudioObjectUnknown)
        if AudioHardwareCreateProcessTap(desc, &t) == noErr { AudioHardwareDestroyProcessTap(t) }
        done(granted)
    }
}

// MARK: запись

protocol CallRecorder: AnyObject {
    var dir: URL { get }
    var started: Date { get }
    /// ключи словаря (что пошло не так при старте)
    var problems: [String] { get }
    func start()
    func stop()
}

/// Настоящая запись: tap процесса Telegram (собеседник) + микрофон (вы)
final class Recorder: CallRecorder {
    let dir: URL
    let started = Date()
    var tap = AudioObjectID(kAudioObjectUnknown)
    var agg = AudioObjectID(kAudioObjectUnknown)
    var procID: AudioDeviceIOProcID?
    var tapFile: AVAudioFile?
    var micFile: AVAudioFile?
    let engine = AVAudioEngine()
    var problems: [String] = []
    let tapQueue = DispatchQueue(label: "tap")
    var tapErrors = 0
    let processIDs: [AudioObjectID]
    let tapName: String

    init(dir: URL, processIDs: [AudioObjectID], name: String) { self.dir = dir; self.processIDs = processIDs; tapName = name }

    func start() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        startTap(processIDs)
        startMic()
    }

    private func startTap(_ ids: [AudioObjectID]) {
        guard !ids.isEmpty else { problems.append("prob.notg"); return }
        let desc = CATapDescription(stereoMixdownOfProcesses: ids)
        desc.uuid = UUID()
        desc.muteBehavior = .unmuted
        desc.isPrivate = true
        desc.name = tapName
        guard AudioHardwareCreateProcessTap(desc, &tap) == noErr else { problems.append("prob.tap"); return }
        var asbd = prop(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        guard let fmt = AVAudioFormat(streamDescription: &asbd) else { problems.append("prob.format"); return }

        let outDev = prop(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0))
        let outUID = stringProp(outDev, kAudioDevicePropertyDeviceUID)
        let conf: [String: Any] = [
            kAudioAggregateDeviceNameKey: tapName,
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        guard AudioHardwareCreateAggregateDevice(conf as CFDictionary, &agg) == noErr else { problems.append("prob.agg"); return }
        do {
            tapFile = try AVAudioFile(forWriting: dir.appendingPathComponent(CallFile.recThem), settings: fmt.settings,
                                      commonFormat: fmt.commonFormat, interleaved: fmt.isInterleaved)
        } catch { problems.append("prob.file"); return }
        let file = tapFile
        AudioDeviceCreateIOProcIDWithBlock(&procID, agg, tapQueue) { [weak self] _, input, _, _, _ in
            // во входных буферах агрегатного устройства сначала идут входы самого устройства вывода, tap — последним
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let last = abl.last else { return }
            var one = AudioBufferList(mNumberBuffers: 1, mBuffers: last)
            guard let f = file, let buf = AVAudioPCMBuffer(pcmFormat: fmt, bufferListNoCopy: &one, deallocator: nil) else {
                self?.tapErrors += 1; return }
            do { try f.write(from: buf) } catch { self?.tapErrors += 1 }
        }
        if AudioDeviceStart(agg, procID) != noErr { problems.append("prob.tapstart") }
    }

    /// Микрофон пишем сырым (моно, канал 0). Системную обработку голоса Apple (voice processing) НЕ включаем:
    /// она действует на микрофон для ВСЕХ программ (замер 17.11.2026 в Помощнике) — Telegram получал бы обработанный звук.
    private func startMic() {
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fmt.sampleRate, channels: 1, interleaved: false),
              let file = try? AVAudioFile(forWriting: dir.appendingPathComponent(CallFile.recMe), settings: mono.settings,
                                          commonFormat: .pcmFormatFloat32, interleaved: false) else {
            problems.append("prob.mic"); return }
        micFile = file
        input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { buf, _ in
            guard let src = buf.floatChannelData, let one = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buf.frameLength),
                  let dst = one.floatChannelData else { return }
            one.frameLength = buf.frameLength
            dst[0].update(from: src[0], count: Int(buf.frameLength))
            try? file.write(from: one)
        }
        do { try engine.start() } catch { problems.append("prob.mic") }
    }

    func stop() {
        if let p = procID { AudioDeviceStop(agg, p); AudioDeviceDestroyIOProcID(agg, p) }
        if agg != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(agg) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        tapFile = nil
        micFile = nil
    }
}

/// Мнимая запись для проверок (CALLS_FAKE=1): «звонок» из готовых файлов пишется в me.caf/them.caf в реальном времени
/// (speed — во сколько раз быстрее). Без файлов — тишина. Микрофон и звук Mac не трогаются.
final class FakeRecorder: CallRecorder {
    let dir: URL
    let started = Date()
    var problems: [String] = []
    private let me: [Float], them: [Float]
    private let speed: Double
    private var pos = 0
    private var timer: DispatchSourceTimer?
    private var meFile: AVAudioFile?, themFile: AVAudioFile?
    private let q = DispatchQueue(label: "fake")
    private(set) var finished = false

    init(dir: URL, source: (me: [Float], them: [Float])?, speed: Double) {
        self.dir = dir; me = source?.me ?? []; them = source?.them ?? []; self.speed = max(0.1, speed)
    }

    func start() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let m = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: RATE, channels: 1, interleaved: false)!
        let s = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: RATE, channels: 2, interleaved: false)!
        meFile = try? AVAudioFile(forWriting: dir.appendingPathComponent(CallFile.recMe), settings: m.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        themFile = try? AVAudioFile(forWriting: dir.appendingPathComponent(CallFile.recThem), settings: s.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: 0.1)
        t.setEventHandler { [weak self] in self?.step(mono: m, stereo: s) }
        timer = t
        t.resume()
    }

    private func step(mono: AVAudioFormat, stereo: AVAudioFormat) {
        let n = Int(RATE * 0.1 * speed)
        let total = max(me.count, them.count)
        if total > 0 && pos >= total { finished = true; return }
        guard let a = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(n)),
              let b = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: AVAudioFrameCount(n)) else { return }
        a.frameLength = AVAudioFrameCount(n); b.frameLength = AVAudioFrameCount(n)
        for i in 0..<n {
            let j = pos + i
            a.floatChannelData![0][i] = j < me.count ? me[j] : 0
            let v: Float = j < them.count ? them[j] : 0
            b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v
        }
        try? meFile?.write(from: a)
        try? themFile?.write(from: b)
        pos += n
    }

    func stop() {
        q.sync {
            timer?.cancel(); timer = nil
            meFile = nil; themFile = nil
        }
    }

    /// прочитать готовые me.caf/them.caf (Synthetic.make) в память
    static func load(_ dir: URL) -> (me: [Float], them: [Float])? {
        func read(_ n: String, first: Bool) -> [Float] {
            let raw = dir.appendingPathComponent(n + ".load.f32").path
            defer { try? FileManager.default.removeItem(atPath: raw) }
            guard decodeMono(dir.appendingPathComponent(n).path, to: raw, rate: RATE, firstChannel: first) != nil, let m = MappedFloats(path: raw) else { return [] }
            return Array(UnsafeBufferPointer(start: m.ptr, count: m.count))
        }
        let a = read(CallFile.recMe, first: true), b = read(CallFile.recThem, first: false)
        return a.isEmpty && b.isEmpty ? nil : (a, b)
    }
}

// MARK: обработка после звонка

struct ProcessOptions {
    var echo = true
    var denoise = true
    var transcribe = true
    var model: String?          // путь к модели whisper (nil — без расшифровки)
    var modelName = ""
    var vad: String?            // путь к модели silero VAD
    var language = "auto"       // код whisper или auto
    var whisper = whisperCLI
}

struct ProcessResult {
    var dir: URL
    var seconds: Double = 0
    var deleted = false
    var notes: [String] = []      // уже переведённые строки
    var transcribed = false
    var echo: [String: Any] = [:]
    var language = ""
}

struct Seg { let start: Double; var end: Double = 0; let who: String; let text: String
    init(start: Double, end: Double = 0, who: String, text: String) { self.start = start; self.end = end; self.who = who; self.text = text } }

func parseSRT(_ path: String, who: String) -> [Seg] {
    guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    var out: [Seg] = []
    for block in s.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n") {
        let lines = block.split(separator: "\n").map(String.init)
        guard lines.count >= 3, let arrow = lines[1].range(of: " --> ") else { continue }
        func secs(_ x: Substring) -> Double? {
            let t = x.replacingOccurrences(of: ",", with: ".").split(separator: ":")
            guard t.count == 3, let h = Double(t[0]), let m = Double(t[1]), let sec = Double(t[2].prefix(while: { $0 != " " })) else { return nil }
            return h * 3600 + m * 60 + sec
        }
        guard let a = secs(lines[1][..<arrow.lowerBound]) else { continue }
        let b = secs(lines[1][arrow.upperBound...]) ?? a
        let text = lines[2...].joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if !text.isEmpty { out.append(Seg(start: a, end: b, who: who, text: text)) }
    }
    return out
}

/// Без наушников микрофон слышит динамик: моя фраза, почти дословно повторяющая фразу собеседника рядом по времени, —
/// это эхо. Whisper на тишине иногда повторяет одну фразу по кругу — оставляем первую.
func cleanSegments(_ segs: [Seg], me: String) -> [Seg] {
    func words(_ t: String) -> Set<String> { Set(t.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { $0.count > 2 }) }
    let theirs = segs.filter { $0.who != me }
    var out = segs.filter { s in
        guard s.who == me else { return true }
        let w = words(s.text)
        guard !w.isEmpty else { return false }
        let near = theirs.filter { abs($0.start - s.start) < 15 }.reduce(Set<String>()) { $0.union(words($1.text)) }
        return Double(w.intersection(near).count) / Double(w.count) <= 0.6
    }
    var seen = Set<String>()
    out = out.sorted { $0.start < $1.start }.filter { seen.insert($0.who + $0.text).inserted }
    return out
}

/// Уровень (дБ) отрезка [a, b) секунд моно-сигнала 16 кГц — медиана по кусочкам 100 мс
/// (границы реплик whisper неточные: хвост соседней громкой фразы не должен «поднимать» тихий отрезок)
func levelDB(_ m: MappedFloats, _ a: Double, _ b: Double) -> Double {
    let i0 = max(0, Int(a * 16000)), i1 = min(m.count, Int(max(b, a + 0.2) * 16000))
    guard i1 > i0 else { return -120 }
    var lv: [Double] = []
    var i = i0
    while i < i1 {
        let n = min(1600, i1 - i)
        var ms: Float = 0
        vDSP_measqv(m.ptr + i, 1, &ms, vDSP_Length(n))
        lv.append(10 * log10(Double(ms) + 1e-12))
        i += 1600
    }
    return percentile(lv, 50)
}

/// Остаток эха, который всё же распознался: моя реплика намного тише моей обычной речи, а собеседник в это время
/// говорит громко — это не я. Мою речь при одновременном разговоре не трогает (она громкая).
func dropQuietEcho(_ segs: [Seg], me: String, meAudio: MappedFloats, themAudio: MappedFloats) -> [Seg] {
    let mine = segs.filter { $0.who == me && $0.end > $0.start }
    guard mine.count >= 2 else { return segs }
    let typical = percentile(mine.map { levelDB(meAudio, $0.start, $0.end) }, 75)
    return segs.filter { s in
        guard s.who == me, s.end > s.start else { return true }
        let l = levelDB(meAudio, s.start, s.end), t = levelDB(themAudio, s.start, s.end)
        return !(l < typical - 12 && t > l + 6)
    }
}

func renderTranscript(_ segs: [Seg], title: String, meta: String) -> String {
    var md = "# \(title)\n\n_\(meta)_\n\n## \(L("tr.conversation"))"
    var last = ""
    for s in segs {
        let t = String(format: "%02d:%02d", Int(s.start) / 60, Int(s.start) % 60)
        md += s.who == last ? "\(s.text) " : "\n\n**\(s.who)** · \(t)\n\(s.text) "
        last = s.who
    }
    if segs.isEmpty { md += "\n\n" + L("tr.empty") }
    return md.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
}

/// Расшифровка из готовых me.m4a и them.m4a → transcript.md. Возвращает язык или nil.
@discardableResult
func transcribeCall(_ dir: URL, opts: ProcessOptions, seconds: Double) -> String? {
    let fm = FileManager.default
    guard let model = opts.model, fm.fileExists(atPath: model), fm.isExecutableFile(atPath: opts.whisper) else { return nil }
    let p = { (n: String) in dir.appendingPathComponent(n).path }
    let meName = L("tr.me"), themName = L("tr.them")
    var segs: [Seg] = []
    var lang = opts.language
    let threads = "\(max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))"
    // сначала моя дорожка: язык определяем по ней. На дорожке собеседника много тишины, и whisper с «auto»
    // угадывал исландский и писал бред (Помощник, 06.11) — поэтому собеседник идёт с моим языком.
    var audio: [String: MappedFloats] = [:]
    for (src, who, name) in [(p(CallFile.me), meName, "me"), (p(CallFile.them), themName, "them")] {
        let wav = p(".\(name).wav"), raw = p(".\(name).f32")
        defer { try? fm.removeItem(atPath: wav); try? fm.removeItem(atPath: raw); try? fm.removeItem(atPath: p(".\(name).srt")) }
        guard decodeMono(src, to: raw, rate: 16000) != nil, let m = MappedFloats(path: raw) else { continue }
        audio[name] = m
        var pos = 0
        guard encodeMono(wav, rate: 16000, as: .wav16, produce: { b, cap in
            let n = min(cap, m.count - pos); if n > 0 { b.update(from: m.ptr + pos, count: n) }; pos += max(0, n); return max(0, n)
        }) else { continue }
        if lang == "auto" {
            let (_, out) = run(opts.whisper, ["-m", model, "-l", "auto", "-dl", "-t", threads, "-f", wav], timeout: 600)
            if let r = out.range(of: "auto-detected language: ") { lang = String(out[r.upperBound...].prefix(while: { $0.isLetter })) }
            if lang == "auto" || lang.isEmpty { lang = "en" }
        }
        // VAD (silero) отдаёт whisper только куски с речью — без выдуманных фраз в паузах
        let vad = opts.vad.map { fm.fileExists(atPath: $0) ? ["--vad", "-vm", $0] : [] } ?? []
        run(opts.whisper, ["-m", model, "-l", lang, "-t", threads, "-mc", "0", "-np", "-osrt", "-of", p(".\(name)")] + vad + ["-f", wav],
            timeout: max(600, seconds * 4))
        segs += parseSRT(p(".\(name).srt"), who: who)
    }
    if let a = audio["me"], let b = audio["them"] { segs = dropQuietEcho(segs, me: meName, meAudio: a, themAudio: b) }
    segs = cleanSegments(segs, me: meName)
    let date = dirDate(dir.lastPathComponent) ?? Date()
    let title = L("tr.title", fmtDateTime(date), fmtDuration(seconds))
    let langName = currentLanguage.locale.localizedString(forLanguageCode: lang) ?? lang
    let md = renderTranscript(segs, title: title, meta: L("tr.meta", opts.modelName, langName))
    try? md.write(toFile: p(CallFile.transcript), atomically: true, encoding: .utf8)
    return lang
}

/// Эхо, шум, громкость и «разговор»: из сырых дорожок (любой формат) → me.m4a, them.m4a, call.m4a.
/// Возвращает статистику очистки эха (пусто — не чистили).
@discardableResult
func makeTracks(_ dir: URL, me: String, them: String, echo: Bool, denoise doDenoise: Bool) -> [String: Any] {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("calls-" + UUID().uuidString)
    try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }
    let t = { (n: String) in tmp.appendingPathComponent(n).path }
    let p = { (n: String) in dir.appendingPathComponent(n).path }
    let sr = Int(RATE)
    guard let nm = decodeMono(me, to: t("me.f32"), rate: RATE, firstChannel: true),
          let nt = decodeMono(them, to: t("them.f32"), rate: RATE), nm > 0 || nt > 0,
          let meRaw = MappedFloats(path: t("me.f32"), writable: true), let themF = MappedFloats(path: t("them.f32")) else { return [:] }
    highpass(meRaw.ptr, meRaw.count, fc: 80, sr: RATE)      // микрофон без гула
    var stats: [String: Any] = [:]
    var meF = meRaw
    if echo, meRaw.count > sr, themF.count > sr, let out = MappedFloats(path: t("clean.f32"), count: min(meRaw.count, themF.count)) {
        stats = EchoCleaner.clean(me: meRaw, them: themF, out: out, sr: sr)
        meF = out
    }
    if doDenoise, meF.count > sr, let out = MappedFloats(path: t("dn.f32"), count: meF.count) {
        denoise(meF, out, sr: sr)
        meF = out
    }
    let gm = speechGain(meF.ptr, meF.count, sr: RATE), gt = speechGain(themF.ptr, themF.count, sr: RATE)
    func track(_ m: MappedFloats, _ g: Float, _ dst: String, _ br: Int) {
        var pos = 0
        encodeMono(dst, rate: RATE, as: .aac(br)) { b, cap in
            let n = min(cap, m.count - pos)
            for i in 0..<max(0, n) { b[i] = softLimit(m.ptr[pos + i] * g) }
            pos += max(0, n); return max(0, n)
        }
    }
    track(meF, gm, p(CallFile.me), 128_000)
    track(themF, gt, p(CallFile.them), 128_000)
    // разговор: собеседник + мой микрофон уже без эха
    var pos = 0
    let total = max(meF.count, themF.count)
    encodeMono(p(CallFile.mix), rate: RATE, as: .aac(160_000)) { b, cap in
        let n = min(cap, total - pos)
        for i in 0..<max(0, n) {
            let j = pos + i
            let a = j < meF.count ? softLimit(meF.ptr[j] * gm) : 0
            let c = j < themF.count ? softLimit(themF.ptr[j] * gt) : 0
            b[i] = 0.9 * softLimit((a + c) / 0.9)
        }
        pos += max(0, n); return max(0, n)
    }
    if !stats.isEmpty, let d = try? JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys]) {
        try? fm.createDirectory(atPath: p(CallFile.raw), withIntermediateDirectories: true)
        try? d.write(to: URL(fileURLWithPath: p(CallFile.echo)))
    }
    return stats
}

/// Сохранить сырую дорожку без потерь (FLAC, моно 48 кГц)
@discardableResult
func saveRaw(_ src: String, _ dst: String, firstChannel: Bool) -> Bool {
    let tmp = dst + ".f32"
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    guard decodeMono(src, to: tmp, rate: RATE, firstChannel: firstChannel) != nil, let m = MappedFloats(path: tmp), m.count > 0 else { return false }
    var pos = 0
    return encodeMono(dst, rate: RATE, as: .flac) { b, cap in
        let n = min(cap, m.count - pos); if n > 0 { b.update(from: m.ptr + pos, count: n) }; pos += max(0, n); return max(0, n)
    }
}

/// Полная обработка записанного звонка (в фоне, по одному)
func processCall(dir: URL, opts: ProcessOptions) -> ProcessResult {
    let fm = FileManager.default
    var res = ProcessResult(dir: dir)
    let them = dir.appendingPathComponent(CallFile.recThem).path
    let me = dir.appendingPathComponent(CallFile.recMe).path
    let len = max(audioDuration(them), audioDuration(me))
    res.seconds = len
    if len < MIN_SECONDS { try? fm.removeItem(at: dir); res.deleted = true; return res }
    if fm.fileExists(atPath: them), peakDB(them) < -80 { res.notes.append(L("note.silent")) }
    if !fm.fileExists(atPath: me) || audioDuration(me) < 1 { res.notes.append(L("note.nomic")) }

    // сырые дорожки — без потерь в raw/: из них можно переобработать запись
    try? fm.createDirectory(at: dir.appendingPathComponent(CallFile.raw), withIntermediateDirectories: true)
    let rawMe = dir.appendingPathComponent(CallFile.rawMe).path, rawThem = dir.appendingPathComponent(CallFile.rawThem).path
    let keptThem = saveRaw(them, rawThem, firstChannel: false)
    let keptMe = saveRaw(me, rawMe, firstChannel: true)
    let kept = keptMe && keptThem && audioDuration(rawMe) > 0 && audioDuration(rawThem) > 0
    res.echo = makeTracks(dir, me: kept ? rawMe : me, them: kept ? rawThem : them, echo: opts.echo, denoise: opts.denoise)
    if kept { try? fm.removeItem(atPath: them); try? fm.removeItem(atPath: me) }

    if opts.transcribe, opts.model != nil {
        if let lang = transcribeCall(dir, opts: opts, seconds: len) { res.transcribed = true; res.language = lang }
    }
    return res
}

/// Повторная обработка (эхо/шум/громкость) из raw/ — расшифровку не трогает
func reprocessCall(dir: URL, opts: ProcessOptions) -> [String: Any] {
    let rawMe = dir.appendingPathComponent(CallFile.rawMe).path, rawThem = dir.appendingPathComponent(CallFile.rawThem).path
    guard FileManager.default.fileExists(atPath: rawMe), FileManager.default.fileExists(atPath: rawThem) else { return [:] }
    return makeTracks(dir, me: rawMe, them: rawThem, echo: opts.echo, denoise: opts.denoise)
}

// MARK: папки и даты

func dirDate(_ name: String) -> Date? {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = DIR_DATE
    return f.date(from: String(name.prefix(19)))
}

func dirName(_ d: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = DIR_DATE
    return f.string(from: d)
}

/// «6 дек., 19:10» на языке программы
func fmtDateTime(_ d: Date) -> String {
    d.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(currentLanguage.locale))
}

/// «6 дек., 19:10» — коротко, для списка (без года)
func fmtShortDate(_ d: Date) -> String {
    // дата и время отдельно, время 24-часовое: короче на всех языках («Dec 6, 06:16», «12월 6일, 06:19»)
    let day = d.formatted(Date.FormatStyle().day().month(.abbreviated).locale(currentLanguage.locale))
    let f = DateFormatter(); f.dateFormat = "HH:mm"
    return day + ", " + f.string(from: d)
}

/// «12 мин», «меньше минуты»
func fmtDuration(_ sec: Double) -> String {
    let s = Int(sec.rounded())
    if s < 60 { return L("dur.lessmin") }
    if s < 3600 { return L("dur.min", "\(s / 60)") }
    return L("dur.hmin", "\(s / 3600)", "\(s / 60 % 60)")
}

func fmtClock(_ sec: Int) -> String {
    sec >= 3600 ? String(format: "%d:%02d:%02d", sec / 3600, sec / 60 % 60, sec % 60) : String(format: "%d:%02d", sec / 60, sec % 60)
}

// Самопроверка функции (хук selftest) — без микрофона, звука Mac и звонков: мнимые звонки из голосов `say`.
import Foundation

enum SelfTest {
    static func run(out: String, dir: URL, opts: ProcessOptions) {
        var r: [String: Any] = [:]
        var ok = true
        func check(_ n: String, _ v: Bool, _ note: String = "") { r[n] = v ? "ok" : "FAIL \(note)"; if !v { ok = false } }
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let t0 = Date()

        // 1. логика «начать/остановить»
        var det = CallDetector()
        var acts: [CallDetector.Action] = []
        for x in [true, true] { acts.append(det.step(inCall: x, recording: false, manual: false, auto: true)) }
        check("detect_start_after_2s", acts == [.none, .start], "\(acts)")
        acts = []
        for _ in 0..<4 { acts.append(det.step(inCall: false, recording: true, manual: false, auto: true)) }
        check("detect_stop_after_4s", acts == [.none, .none, .none, .stop], "\(acts)")
        var det2 = CallDetector()
        let offActs = (0..<5).map { _ in det2.step(inCall: true, recording: false, manual: false, auto: false) }
        check("detect_auto_off_never_starts", !offActs.contains(.start))
        var det3 = CallDetector()
        let manActs = (0..<10).map { _ in det3.step(inCall: false, recording: true, manual: true, auto: true) }
        check("detect_manual_not_autostopped", !manActs.contains(.stop))

        // 2. имена папок
        let now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970).rounded())
        check("folder_name_roundtrip", dirDate(dirName(now)) == now)

        // 3. разбор SRT и чистка сегментов
        let srt = dir.appendingPathComponent("t.srt").path
        try? "1\n00:00:01,000 --> 00:00:03,000\nHello there friend\n\n2\n00:01:02,500 --> 00:01:04,000\nSecond line\n".write(toFile: srt, atomically: true, encoding: .utf8)
        let segs = parseSRT(srt, who: "A")
        check("srt_parse", segs.count == 2 && abs(segs[1].start - 62.5) < 0.01 && segs[0].text == "Hello there friend", "\(segs)")
        let cleaned = cleanSegments([Seg(start: 1, who: "B", text: "seven green apples ready"),
                                     Seg(start: 1.3, who: "A", text: "seven green apples ready"),       // эхо
                                     Seg(start: 5, who: "A", text: "blue river project"),
                                     Seg(start: 9, who: "A", text: "blue river project")], me: "A")      // повтор
        check("segments_echo_and_repeat_removed", cleaned.count == 2 && cleaned.map(\.text) == ["seven green apples ready", "blue river project"], "\(cleaned)")

        // 4. звонок без наушников: эхо найдено и убрано
        let call = dir.appendingPathComponent("2026-12-06 10-00-00")
        let (len, meStarts, themStarts) = Synthetic.make(dir: call, echo: true)
        r["synthetic_seconds"] = (len * 10).rounded() / 10
        var o = opts
        o.echo = true; o.denoise = true
        let res = processCall(dir: call, opts: o)
        check("call_kept", !res.deleted && fm.fileExists(atPath: call.path))
        for f in [CallFile.me, CallFile.them, CallFile.mix, CallFile.rawMe, CallFile.rawThem, CallFile.echo] {
            check("file_" + f, fm.fileExists(atPath: call.appendingPathComponent(f).path))
        }
        check("recording_files_removed", !fm.fileExists(atPath: call.appendingPathComponent(CallFile.recMe).path))
        let dMix = audioDuration(call.appendingPathComponent(CallFile.mix).path)
        check("mix_duration", abs(dMix - len) < 0.5, "\(dMix) vs \(len)")
        check("raw_lossless_duration", abs(audioDuration(call.appendingPathComponent(CallFile.rawMe).path) - len) < 0.05)
        let e = res.echo
        r["echo_stats"] = e.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
        check("echo_detected", e["echo"] as? Bool == true, "\(e)")
        check("echo_delay_35ms", abs((e["delay_ms"] as? Double ?? 0) - 35) < 3, "\(e["delay_ms"] ?? "-")")
        check("echo_removed_10db", (e["erle_total_db"] as? Double ?? 0) >= 10, "\(e["erle_total_db"] ?? "-")")
        check("levels_speech", peakDB(call.appendingPathComponent(CallFile.me).path) > -12 && peakDB(call.appendingPathComponent(CallFile.them).path) > -12)

        // 5. в наушниках: эха нет — дорожку не трогаем
        let hp = dir.appendingPathComponent("2026-12-06 11-00-00")
        Synthetic.make(dir: hp, echo: false)
        let res2 = processCall(dir: hp, opts: o)
        check("headphones_no_echo", res2.echo["echo"] as? Bool == false, "\(res2.echo)")

        // 6. короткая запись (< 15 с) — не звонок, удаляется
        let short = dir.appendingPathComponent("2026-12-06 12-00-00")
        try? fm.createDirectory(at: short, withIntermediateDirectories: true)
        Synthetic.write([Float](repeating: 0.01, count: Int(RATE * 5)), channels: 1, to: short.appendingPathComponent(CallFile.recMe))
        Synthetic.write([Float](repeating: 0.01, count: Int(RATE * 5)), channels: 2, to: short.appendingPathComponent(CallFile.recThem))
        let res3 = processCall(dir: short, opts: o)
        check("short_call_deleted", res3.deleted && !fm.fileExists(atPath: short.path))

        // 7. пустой звук собеседника (нет разрешения «Запись звука») — понятное предупреждение
        let mute = dir.appendingPathComponent("2026-12-06 13-00-00")
        try? fm.createDirectory(at: mute, withIntermediateDirectories: true)
        Synthetic.write((0..<Int(RATE * 20)).map { Float(sin(Double($0) * 0.05)) * 0.2 }, channels: 1, to: mute.appendingPathComponent(CallFile.recMe))
        Synthetic.write([Float](repeating: 0, count: Int(RATE * 20)), channels: 2, to: mute.appendingPathComponent(CallFile.recThem))
        var o2 = o; o2.transcribe = false
        let res4 = processCall(dir: mute, opts: o2)
        check("silent_peer_warning", res4.notes.contains(L("note.silent")), "\(res4.notes)")

        // 8. whisper-cli внутри программы запускается
        let (code, help) = SelfTestRun.whisperHelp()
        check("whisper_cli_bundled", code == 0 && help.contains("--vad"), "code \(code)")

        // 9. расшифровка «кто что сказал» — если модель установлена в «Компонентах»
        if opts.model != nil {
            let md = (try? String(contentsOf: call.appendingPathComponent(CallFile.transcript), encoding: .utf8)) ?? ""
            r["transcript"] = md
            check("transcript_written", res.transcribed && !md.isEmpty)
            let blocks = parseBlocks(md)
            let meText = blocks.filter { $0.0 == L("tr.me") }.map(\.1).joined(separator: " ").lowercased()
            let themText = blocks.filter { $0.0 == L("tr.them") }.map(\.1).joined(separator: " ").lowercased()
            check("transcript_me_said_blue_river", meText.contains("blue river"), meText)
            check("transcript_them_said_green_apples", themText.contains("green apples"), themText)
            check("transcript_no_echo_in_me", !meText.contains("green apples") && !meText.contains("thursday"), meText)
            check("transcript_language_en", res.language == "en", res.language)
            check("transcript_order", blocks.first?.0 == L("tr.me") && blocks.count >= 4, "\(blocks.map(\.0))")
            r["starts"] = "me \(meStarts.map { Int($0) }) them \(themStarts.map { Int($0) })"
        } else {
            r["transcript"] = "пропущено: модель не установлена"   // i18n-ignore: отчёт проверки
        }
        r["seconds"] = Int(Date().timeIntervalSince(t0))
        r["ALL"] = ok ? "ok" : "FAIL"
        if let d = try? JSONSerialization.data(withJSONObject: r, options: [.prettyPrinted, .sortedKeys]) { try? d.write(to: URL(fileURLWithPath: out)) }
    }

    /// реплики расшифровки: (кто, текст)
    static func parseBlocks(_ md: String) -> [(String, String)] {
        var out: [(String, String)] = []
        for part in md.components(separatedBy: "\n\n**").dropFirst() {
            guard let end = part.range(of: "**") else { continue }
            let who = String(part[..<end.lowerBound])
            let rest = part[end.upperBound...]
            let text = rest.split(separator: "\n", maxSplits: 1).dropFirst().joined()
            out.append((who, text))
        }
        return out
    }
}

enum SelfTestRun {
    static func whisperHelp() -> (Int32, String) { run(whisperCLI, ["--help"], timeout: 20) }
}

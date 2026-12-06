// Мнимый звонок для проверок: два голоса macOS (`say -o`, в файл — из динамиков ничего не звучит) по очереди,
// в «моём микрофоне» — эхо собеседника (как без наушников) и тихий шум. Микрофон и звук Mac не трогаются.
import AVFoundation
import Foundation

enum Synthetic {
    static let me = ["Hello, this is a short test of the blue river project.",
                     "I would like to discuss the budget for next week.",
                     "Perfect, then I will send the contract tomorrow morning."]
    static let them = ["Sure, I have seven green apples and the invoice is ready.",
                       "Let us meet on Thursday at three o'clock.",
                       "Great, thank you, talk to you soon."]
    static let meVoice = "Kathy", themVoice = "Fred"
    static let sr = 48000.0

    /// Голос в моно float 48 кГц
    static func speak(_ text: String, voice: String, tmp: URL) -> [Float] {
        let f = tmp.appendingPathComponent("say-\(UUID().uuidString).aiff")
        defer { try? FileManager.default.removeItem(at: f) }
        run("/usr/bin/say", ["-v", voice, "-o", f.path, text], timeout: 60)
        let raw = f.path + ".f32"
        defer { try? FileManager.default.removeItem(atPath: raw) }
        guard let n = decodeMono(f.path, to: raw, rate: sr), n > 0, let m = MappedFloats(path: raw) else { return [] }
        return Array(UnsafeBufferPointer(start: m.ptr, count: m.count))
    }

    /// Собрать звонок: me.caf (моно, как микрофон) и them.caf (стерео, как звук Telegram).
    /// echo — эхо собеседника в микрофоне (без наушников). Возвращает (длительность, времена начала моих и его фраз).
    @discardableResult
    static func make(dir: URL, echo: Bool = true, echoDelayMs: Double = 35, minLength: Double = 0) -> (Double, [Double], [Double]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = fm.temporaryDirectory.appendingPathComponent("calls-synth-\(UUID().uuidString)")
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let gap = Int(0.7 * sr)
        var meT: [Float] = [], themT: [Float] = []
        var meStarts: [Double] = [], themStarts: [Double] = []
        func pad(_ a: inout [Float], to n: Int) { if a.count < n { a += [Float](repeating: 0, count: n - a.count) } }
        var t = Int(0.5 * sr)
        for i in 0..<me.count {
            let a = speak(me[i], voice: meVoice, tmp: tmp)
            pad(&meT, to: t); pad(&themT, to: t)
            meStarts.append(Double(t) / sr)
            meT += a.map { $0 * 0.5 }
            t = meT.count + gap
            let b = speak(them[i], voice: themVoice, tmp: tmp)
            pad(&meT, to: t); pad(&themT, to: t)
            themStarts.append(Double(t) / sr)
            themT += b.map { $0 * 0.6 }
            t = themT.count + gap
        }
        let total = max(t, Int(minLength * sr))
        pad(&meT, to: total); pad(&themT, to: total)
        if echo {
            // динамик → комната → микрофон: задержка, приглушение, лёгкий «завал» верхов и отражение
            let d = Int(echoDelayMs / 1000 * sr), d2 = d + Int(0.012 * sr)
            var lp: Float = 0
            for i in 0..<total {
                let s1 = i >= d ? themT[i - d] : 0, s2 = i >= d2 ? themT[i - d2] : 0
                lp += 0.6 * ((0.55 * s1 + 0.2 * s2) - lp)
                meT[i] += lp
            }
        }
        var seed: UInt32 = 7
        for i in 0..<total {      // тихий шум комнаты (~-60 дБ)
            seed = seed &* 1664525 &+ 1013904223
            meT[i] += (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.002
        }
        write(meT, channels: 1, to: dir.appendingPathComponent("me.caf"))
        write(themT, channels: 2, to: dir.appendingPathComponent("them.caf"))
        return (Double(total) / sr, meStarts, themStarts)
    }

    static func write(_ x: [Float], channels: AVAudioChannelCount, to url: URL) {
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: channels, interleaved: false),
              let f = try? AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false) else { return }
        var pos = 0
        while pos < x.count {
            let n = min(32768, x.count - pos)
            guard let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)), let d = b.floatChannelData else { return }
            b.frameLength = AVAudioFrameCount(n)
            for c in 0..<Int(channels) { x.withUnsafeBufferPointer { d[c].update(from: $0.baseAddress! + pos, count: n) } }
            try? f.write(from: b)
            pos += n
        }
    }
}

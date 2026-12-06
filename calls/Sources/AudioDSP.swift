// Обработка звука звонка без ffmpeg и Python — только AVFoundation и Accelerate (всё внутри программы, ничего ставить не нужно).
//
// В Помощнике DStudio это делали ffmpeg (Homebrew) и callclean.py (numpy). Здесь то же самое на Swift:
//   · decodeMono — любой файл → моно float32 нужной частоты (сырые .f32 во временной папке, читаются через mmap);
//   · EchoCleaner — перенос callclean.py один в один: GCC-PHAT (задержка динамик → микрофон), NLMS по частотным
//     полосам (~340 мс хвоста), Винер для остатка эха, «умный микшер» (глушит микрофон, когда говорит только собеседник);
//   · denoise — лёгкое шумоподавление (вместо ffmpeg afftdn nr=10);
//   · громкость «как у речи в подкастах» (вместо loudnorm) + мягкий ограничитель;
//   · запись .m4a (AAC), .flac (без потерь), .wav 16 кГц (для whisper).
import AVFoundation
import Accelerate
import Foundation

// MARK: файлы float32 через mmap (часовой звонок не занимает память)

final class MappedFloats {
    let count: Int
    let ptr: UnsafeMutablePointer<Float>
    private let base: UnsafeMutableRawPointer?
    private let bytes: Int

    /// count: создать файл нужной длины (нули) и открыть на запись; writable без count — открыть готовый на запись
    init?(path: String, count wantCount: Int? = nil, writable: Bool = false) {
        let fd: Int32
        let rw = wantCount != nil || writable
        if let n = wantCount {
            fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
            guard fd >= 0 else { return nil }
            if ftruncate(fd, off_t(max(1, n) * 4)) != 0 { close(fd); return nil }
            count = n
        } else {
            fd = open(path, writable ? O_RDWR : O_RDONLY)
            guard fd >= 0 else { return nil }
            var st = stat()
            fstat(fd, &st)
            count = Int(st.st_size) / 4
        }
        bytes = max(4, count * 4)
        let prot = rw ? PROT_READ | PROT_WRITE : PROT_READ
        let p = mmap(nil, bytes, prot, MAP_SHARED, fd, 0)
        close(fd)
        guard let p, p != MAP_FAILED else { return nil }
        base = p
        ptr = p.assumingMemoryBound(to: Float.self)
    }

    deinit { if let b = base { msync(b, bytes, MS_SYNC); munmap(b, bytes) } }

    @inline(__always) subscript(i: Int) -> Float { ptr[i] }
}

// MARK: чтение и запись звука

/// Любой звуковой файл → моно float32 (сырые отсчёты) с частотой `rate`. firstChannel: взять канал 0 (микрофон),
/// иначе — среднее каналов. Возвращает число отсчётов или nil.
@discardableResult
func decodeMono(_ src: String, to dst: String, rate: Double, firstChannel: Bool = false) -> Int? {
    guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: src)) else { return nil }
    let inFmt = f.processingFormat
    guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inFmt.sampleRate, channels: 1, interleaved: false),
          let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else { return nil }
    FileManager.default.createFile(atPath: dst, contents: nil)
    guard let out = FileHandle(forWritingAtPath: dst) else { return nil }
    defer { try? out.close() }
    let chunk: AVAudioFrameCount = 32768
    guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: chunk) else { return nil }
    let conv = inFmt.sampleRate == rate ? nil : AVAudioConverter(from: mono, to: outFmt)
    var total = 0
    var eof = false

    func readMono() -> AVAudioPCMBuffer? {
        guard !eof else { return nil }
        do { try f.read(into: inBuf, frameCount: chunk) } catch { eof = true; return nil }
        let n = inBuf.frameLength
        if n == 0 { eof = true; return nil }
        guard let m = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: n), let src = inBuf.floatChannelData, let d = m.floatChannelData else { return nil }
        m.frameLength = n
        let ch = Int(inFmt.channelCount)
        if firstChannel || ch == 1 {
            d[0].update(from: src[0], count: Int(n))
        } else {
            vDSP_vclr(d[0], 1, vDSP_Length(n))
            for c in 0..<ch { vDSP_vadd(d[0], 1, src[c], 1, d[0], 1, vDSP_Length(n)) }
            var k = 1 / Float(ch)
            vDSP_vsmul(d[0], 1, &k, d[0], 1, vDSP_Length(n))
        }
        return m
    }
    func write(_ b: AVAudioPCMBuffer) {
        guard let d = b.floatChannelData, b.frameLength > 0 else { return }
        out.write(Data(bytes: d[0], count: Int(b.frameLength) * 4))
        total += Int(b.frameLength)
    }

    if let conv {
        let cap = AVAudioFrameCount(Double(chunk) * rate / inFmt.sampleRate) + 1024
        while true {
            guard let ob = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return nil }
            var err: NSError?
            let st = conv.convert(to: ob, error: &err) { _, status in
                if let b = readMono() { status.pointee = .haveData; return b }
                status.pointee = .endOfStream; return nil
            }
            write(ob)
            if st == .endOfStream || st == .error { break }
            if st == .inputRanDry && eof { break }
        }
    } else {
        while let b = readMono() { write(b) }
    }
    return total
}

enum AudioOut { case aac(Int), flac, wav16 }

/// Сырые float32 (через продюсер кусков) → файл. produce(буфер, макс) возвращает сколько записал, 0 — конец.
@discardableResult
func encodeMono(_ dst: String, rate: Double, as kind: AudioOut, produce: (UnsafeMutablePointer<Float>, Int) -> Int) -> Bool {
    var settings: [String: Any] = [AVSampleRateKey: rate, AVNumberOfChannelsKey: 1]
    switch kind {
    case .aac(let br): settings[AVFormatIDKey] = kAudioFormatMPEG4AAC; settings[AVEncoderBitRateKey] = br
    case .flac: settings[AVFormatIDKey] = kAudioFormatFLAC; settings[AVEncoderBitDepthHintKey] = 24
    case .wav16: settings[AVFormatIDKey] = kAudioFormatLinearPCM; settings[AVLinearPCMBitDepthKey] = 16
        settings[AVLinearPCMIsFloatKey] = false; settings[AVLinearPCMIsBigEndianKey] = false
    }
    try? FileManager.default.removeItem(atPath: dst)
    guard let f = try? AVAudioFile(forWriting: URL(fileURLWithPath: dst), settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false),
          let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 32768), let d = buf.floatChannelData else { return false }
    while true {
        let n = produce(d[0], 32768)
        if n <= 0 { break }
        buf.frameLength = AVAudioFrameCount(n)
        do { try f.write(from: buf) } catch { return false }
    }
    return true
}

/// Файл → .wav 16 кГц моно (вход whisper)
@discardableResult
func toWav16(_ src: String, _ dst: String) -> Bool {
    let tmp = dst + ".f32"
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    guard decodeMono(src, to: tmp, rate: 16000) != nil, let m = MappedFloats(path: tmp) else { return false }
    var pos = 0
    return encodeMono(dst, rate: 16000, as: .wav16) { p, cap in
        let n = min(cap, m.count - pos); if n > 0 { p.update(from: m.ptr + pos, count: n) }; pos += max(0, n); return max(0, n)
    }
}

func audioDuration(_ path: String) -> Double {
    guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return 0 }
    return Double(f.length) / f.fileFormat.sampleRate
}

/// Максимальная громкость файла в дБ (тишина = -91)
func peakDB(_ path: String) -> Double {
    guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
          let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 32768) else { return -91 }
    var peak: Float = 0
    while (try? f.read(into: b, frameCount: 32768)) != nil, b.frameLength > 0, let d = b.floatChannelData {
        for c in 0..<Int(b.format.channelCount) {
            var m: Float = 0
            vDSP_maxmgv(d[c], 1, &m, vDSP_Length(b.frameLength))
            peak = max(peak, m)
        }
    }
    return peak > 0 ? max(-91, 20 * log10(Double(peak))) : -91
}

// MARK: простые фильтры

/// ФВЧ 2-го порядка (Баттерворт) на месте — убрать гул ниже `fc`
func highpass(_ x: UnsafeMutablePointer<Float>, _ n: Int, fc: Double, sr: Double) {
    let w0 = 2 * Double.pi * fc / sr, alpha = sin(w0) / (2 * 0.7071067811865476), c = cos(w0)
    let a0 = 1 + alpha
    let b0 = (1 + c) / 2 / a0, b1 = -(1 + c) / a0, b2 = (1 + c) / 2 / a0, a1 = -2 * c / a0, a2 = (1 - alpha) / a0
    var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
    for i in 0..<n {
        let x0 = Double(x[i])
        let y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x0; y2 = y1; y1 = y0
        x[i] = Float(y0)
    }
}

/// Усиление до громкости речи ≈ -20 дБ (среднее по кадрам, где есть звук). Тишина не «раздувается».
func speechGain(_ x: UnsafePointer<Float>, _ n: Int, sr: Double, targetDB: Double = -20) -> Float {
    let w = max(1, Int(sr * 0.02))
    var levels: [Double] = []
    var i = 0
    while i + w <= n {
        var ms: Float = 0
        vDSP_measqv(x + i, 1, &ms, vDSP_Length(w))
        levels.append(10 * log10(Double(ms) + 1e-12))
        i += w
    }
    guard let top = levels.max(), top > -70 else { return 1 }
    let active = levels.filter { $0 > max(-60, top - 40) }
    guard !active.isEmpty else { return 1 }
    let meanPow = active.reduce(0) { $0 + pow(10, $1 / 10) } / Double(active.count)
    let db = 10 * log10(meanPow)
    return Float(min(30, max(0.1, pow(10, (targetDB - db) / 20))))
}

/// Мягкий ограничитель: до `knee` — как есть, выше — плавно к 1
@inline(__always) func softLimit(_ v: Float, knee: Float = 0.84) -> Float {
    let a = abs(v)
    guard a > knee else { return v }
    let r = 1 - knee
    let y = knee + r * tanh((a - knee) / r)
    return v < 0 ? -y : y
}

// MARK: БПФ (вещественное) поверх vDSP

final class RealFFT {
    let n: Int
    let half: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private let re: UnsafeMutablePointer<Float>
    private let im: UnsafeMutablePointer<Float>

    init(_ n: Int) {
        self.n = n; half = n / 2
        log2n = vDSP_Length(log2(Double(n)).rounded())
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        re = .allocate(capacity: n / 2); im = .allocate(capacity: n / 2)
    }
    deinit { vDSP_destroy_fftsetup(setup); re.deallocate(); im.deallocate() }

    /// x[n] → настоящие значения ДПФ X[0…n/2] (как numpy.fft.rfft)
    func forward(_ x: UnsafePointer<Float>, _ oRe: UnsafeMutablePointer<Float>, _ oIm: UnsafeMutablePointer<Float>) {
        var sp = DSPSplitComplex(realp: re, imagp: im)
        x.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ctoz($0, 2, &sp, 1, vDSP_Length(half)) }
        vDSP_fft_zrip(setup, &sp, 1, log2n, FFTDirection(kFFTDirection_Forward))
        oRe[0] = re[0] * 0.5; oIm[0] = 0
        oRe[half] = im[0] * 0.5; oIm[half] = 0
        for k in 1..<half { oRe[k] = re[k] * 0.5; oIm[k] = im[k] * 0.5 }
    }

    /// X[0…n/2] → x[n] (как numpy.fft.irfft)
    func inverse(_ iRe: UnsafePointer<Float>, _ iIm: UnsafePointer<Float>, _ x: UnsafeMutablePointer<Float>) {
        re[0] = iRe[0]; im[0] = iRe[half]
        for k in 1..<half { re[k] = iRe[k]; im[k] = iIm[k] }
        var sp = DSPSplitComplex(realp: re, imagp: im)
        vDSP_fft_zrip(setup, &sp, 1, log2n, FFTDirection(kFFTDirection_Inverse))
        x.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ztoc(&sp, 1, $0, 2, vDSP_Length(half)) }
        var s = 1 / Float(n)
        vDSP_vsmul(x, 1, &s, x, 1, vDSP_Length(n))
    }
}

/// Перцентиль как numpy.percentile (линейная интерполяция)
func percentile(_ v: [Double], _ q: Double) -> Double {
    guard !v.isEmpty else { return 0 }
    let s = v.sorted()
    let pos = q / 100 * Double(s.count - 1)
    let lo = Int(pos.rounded(.down)), hi = min(s.count - 1, lo + 1)
    return s[lo] + (s[hi] - s[lo]) * (pos - Double(lo))
}

// MARK: очистка эха (перенос callclean.py)

enum EchoCleaner {
    static let minConfidence = 40.0   // замер 17.11.2026: звонки с эхом 120–1900, без эха 9–10

    /// (задержка эталона внутри микрофона в отсчётах; уверенность пика). Кросс-спектр усредняется блоками ~11 с.
    static func gccDelay(_ d: UnsafePointer<Float>, _ dn: Int, _ x: UnsafePointer<Float>, _ xn: Int, sr: Int, maxMs: Int = 400, minutes: Int = 10) -> (Int, Double) {
        let B = 1 << 19
        let L = min(dn, xn, minutes * 60 * sr)
        let fft = RealFFT(2 * B)
        let K = B + 1
        var accR = [Double](repeating: 0, count: K), accI = [Double](repeating: 0, count: K)
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: 2 * B); defer { buf.deallocate() }
        let dR = UnsafeMutablePointer<Float>.allocate(capacity: K), dI = UnsafeMutablePointer<Float>.allocate(capacity: K)
        let xR = UnsafeMutablePointer<Float>.allocate(capacity: K), xI = UnsafeMutablePointer<Float>.allocate(capacity: K)
        defer { dR.deallocate(); dI.deallocate(); xR.deallocate(); xI.deallocate() }
        var any = false
        var s = 0
        while s < max(1, L - B / 4) {
            let n = min(B, L - s)
            if n < sr { break }
            buf.update(repeating: 0, count: 2 * B); buf.update(from: d + s, count: n); fft.forward(buf, dR, dI)
            buf.update(repeating: 0, count: 2 * B); buf.update(from: x + s, count: n); fft.forward(buf, xR, xI)
            for k in 0..<K {
                let a = Double(dR[k]), b = Double(dI[k]), c = Double(xR[k]), e = Double(xI[k])
                accR[k] += a * c + b * e
                accI[k] += b * c - a * e
            }
            any = true
            s += B
        }
        guard any else { return (0, 0) }
        let fR = UnsafeMutablePointer<Float>.allocate(capacity: K), fI = UnsafeMutablePointer<Float>.allocate(capacity: K)
        defer { fR.deallocate(); fI.deallocate() }
        var nonzero = false
        for k in 0..<K {
            let fr = Double(k) * Double(sr) / Double(2 * B)
            if fr < 100 || fr > 4000 { fR[k] = 0; fI[k] = 0; continue }
            let m = (accR[k] * accR[k] + accI[k] * accI[k]).squareRoot() + 1e-12
            fR[k] = Float(accR[k] / m); fI[k] = Float(accI[k] / m)
            if accR[k] != 0 || accI[k] != 0 { nonzero = true }
        }
        guard nonzero else { return (0, 0) }
        fft.inverse(fR, fI, buf)
        let lag = maxMs * sr / 1000
        var r = [Double](); r.reserveCapacity(2 * lag + 1)
        for i in (2 * B - lag)..<(2 * B) { r.append(Double(abs(buf[i]))) }
        for i in 0...lag { r.append(Double(abs(buf[i]))) }
        var best = 0
        for i in r.indices where r[i] > r[best] { best = i }
        let med = percentile(r, 50)
        return (best - lag, r[best] / (med + 1e-12))
    }

    /// me/them — моно float32 одной частоты, out — нули длины min(me, them). Возвращает статистику (как callclean.py).
    static func clean(me: MappedFloats, them: MappedFloats, out: MappedFloats, sr: Int) -> [String: Any] {
        let L = min(me.count, them.count, out.count)
        var stats: [String: Any] = [:]
        let (delay, conf) = gccDelay(me.ptr, L, them.ptr, L, sr: sr)
        stats["delay_ms"] = (Double(delay) * 1000 / Double(sr) * 10).rounded() / 10
        stats["confidence"] = (conf * 10).rounded() / 10
        if conf < minConfidence || delay < -Int(0.005 * Double(sr)) {
            // собеседника в микрофоне не слышно (наушники) — чистить нечего, дорожку не трогаем
            stats["echo"] = false
            out.ptr.update(from: me.ptr, count: L)
            return stats
        }
        stats["echo"] = true
        let shift = max(0, delay - Int(0.010 * Double(sr)))

        let N = sr >= 32000 ? 1024 : 512
        let hop = N / 2
        var win = [Float](repeating: 0, count: N)
        for i in 0..<N { win[i] = Float((0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(N))).squareRoot()) }
        let F = 1 + (L + N) / hop
        let K = N / 2 + 1
        let bLo = Int(200 * N / sr), bHi = Int(4000 * N / sr)
        let C = 1024
        let fft = RealFFT(N)
        let frame = UnsafeMutablePointer<Float>.allocate(capacity: N); defer { frame.deallocate() }

        // кадры f0..<f1 сигнала x (со сдвигом s) → спектры [n*K]
        func frames(_ x: MappedFloats, _ f0: Int, _ f1: Int, _ s: Int, _ oR: UnsafeMutablePointer<Float>, _ oI: UnsafeMutablePointer<Float>) {
            for i in 0..<(f1 - f0) {
                let st = (f0 + i) * hop - N - s
                for j in 0..<N {
                    let t = st + j
                    frame[j] = (t >= 0 && t < L) ? x.ptr[t] * win[j] : 0
                }
                fft.forward(frame, oR + i * K, oI + i * K)
            }
        }
        func alloc(_ n: Int) -> UnsafeMutablePointer<Float> { let p = UnsafeMutablePointer<Float>.allocate(capacity: n); p.initialize(repeating: 0, count: n); return p }
        let DR = alloc(C * K), DI = alloc(C * K), XR = alloc(C * K), XI = alloc(C * K)
        let ER = alloc(C * K), EI = alloc(C * K), YR = alloc(C * K), YI = alloc(C * K)
        defer { [DR, DI, XR, XI, ER, EI, YR, YI].forEach { $0.deallocate() } }

        // предварительный проход: энергии кадров в речевой полосе и средняя мощность эталона по полосам
        var fd = [Double](repeating: 0, count: F), fx = [Double](repeating: 0, count: F)
        var xmean = [Double](repeating: 0, count: K)
        var f0 = 0
        while f0 < F {
            let f1 = min(F, f0 + C)
            frames(me, f0, f1, 0, DR, DI)
            frames(them, f0, f1, shift, XR, XI)
            for i in 0..<(f1 - f0) {
                var sd = 0.0, sx = 0.0
                for k in 0..<K {
                    let o = i * K + k
                    let pd = Double(DR[o] * DR[o] + DI[o] * DI[o]), px = Double(XR[o] * XR[o] + XI[o] * XI[o])
                    if k >= bLo && k < bHi { sd += pd; sx += px }
                    xmean[k] += px
                }
                fd[f0 + i] = sd; fx[f0 + i] = sx
            }
            f0 = f1
        }
        for k in 0..<K { xmean[k] /= Double(F) }
        let posD = fd.filter { $0 > 0 }, posX = fx.filter { $0 > 0 }
        let noiseD = posD.isEmpty ? 1e-12 : percentile(posD, 10)
        let noiseX = posX.isEmpty ? 1e-12 : percentile(posX, 10)
        let farOn = fx.map { $0 > noiseX * 30 }

        let taps = Int((0.34 * Double(sr) / Double(hop)).rounded(.up))
        // раскладка [t][K]: новый кадр эталона — t = 0
        let WR = alloc(taps * K), WI = alloc(taps * K), XbR = alloc(taps * K), XbI = alloc(taps * K)
        defer { [WR, WI, XbR, XbI].forEach { $0.deallocate() } }
        var reg = [Float](repeating: 0, count: K)
        for k in 0..<K { reg[k] = Float(Double(taps) * (0.02 * xmean[k] + 1e-10)) }
        let mu0: Float = 0.3
        var smE = 0.0, smD = 0.0
        var laSum = [Double](repeating: 0, count: K), lbSum = [Double](repeating: 0, count: K)
        var lCnt = 0
        var acc = [Float](repeating: 0, count: K)
        let hang = Int(0.25 * Double(sr) / Double(hop))
        var cnt = 0
        var v: Float = 1
        var sumD = 0.0, sumE = 0.0, sumS = 0.0
        var muted = 0, dt = 0
        var yR = [Float](repeating: 0, count: K), yI = [Float](repeating: 0, count: K)
        var eR = [Float](repeating: 0, count: K), eI = [Float](repeating: 0, count: K)
        var mu = [Float](repeating: 0, count: K), pb = [Float](repeating: 0, count: K)
        var a = [Float](repeating: 0.3, count: K), b = [Float](repeating: 0, count: K)
        var Rs = [Float](repeating: 0, count: C * K)
        var pe = [Float](repeating: 0, count: C * K), py = [Float](repeating: 0, count: C * K), pxA = [Float](repeating: 0, count: C * K)
        var G = [Float](repeating: 0, count: K), G2 = [Float](repeating: 0, count: K)
        let tmpR = alloc(K), tmpI = alloc(K), outFrame = alloc(N)
        defer { tmpR.deallocate(); tmpI.deallocate(); outFrame.deallocate() }

        f0 = 0
        while f0 < F {
            let f1 = min(F, f0 + C)
            let n = f1 - f0
            frames(me, f0, f1, 0, DR, DI)
            frames(them, f0, f1, shift, XR, XI)
            for i in 0..<n {
                // сдвиг истории эталона
                (XbR + K).update(from: XbR, count: (taps - 1) * K)
                (XbI + K).update(from: XbI, count: (taps - 1) * K)
                XbR.update(from: XR + i * K, count: K); XbI.update(from: XI + i * K, count: K)
                for k in 0..<K { yR[k] = 0; yI[k] = 0; pb[k] = 0 }
                for t in 0..<taps {
                    let o = t * K
                    for k in 0..<K {
                        let wr = WR[o + k], wi = WI[o + k], xr = XbR[o + k], xi = XbI[o + k]
                        yR[k] += wr * xr - wi * xi
                        yI[k] += wr * xi + wi * xr
                        pb[k] += xr * xr + xi * xi
                    }
                }
                var ed = 0.0, dd = 0.0
                for k in 0..<K {
                    eR[k] = DR[i * K + k] - yR[k]; eI[k] = DI[i * K + k] - yI[k]
                    if k >= bLo && k < bHi {
                        ed += Double(eR[k] * eR[k] + eI[k] * eI[k])
                        dd += Double(DR[i * K + k] * DR[i * K + k] + DI[i * K + k] * DI[i * K + k])
                    }
                }
                // защита от расхождения: ошибка стабильно (~0.5 с) вчетверо больше самого микрофона — фильтр сбрасываем
                smE = 0.95 * smE + 0.05 * ed
                smD = 0.95 * smD + 0.05 * dd
                if smE > 4 * smD && smD > noiseD {
                    WR.update(repeating: 0, count: taps * K); WI.update(repeating: 0, count: taps * K)
                    smE = smD
                }
                if ed > 2 * dd + 1e-20 {
                    for k in 0..<K { eR[k] = DR[i * K + k]; eI[k] = DI[i * K + k] }
                }
                for k in 0..<K {
                    YR[i * K + k] = yR[k]; YI[i * K + k] = yI[k]
                    ER[i * K + k] = eR[k]; EI[i * K + k] = eI[k]
                    let ey = yR[k] * yR[k] + yI[k] * yI[k], ee = eR[k] * eR[k] + eI[k] * eI[k]
                    mu[k] = mu0 * (ey + 0.03 * ee) / (ey + ee + 1e-12) / (pb[k] + reg[k])
                }
                for t in 0..<taps {
                    let o = t * K
                    for k in 0..<K {
                        let xr = XbR[o + k], xi = XbI[o + k]
                        WR[o + k] += mu[k] * (xr * eR[k] + xi * eI[k])
                        WI[o + k] += mu[k] * (xr * eI[k] - xi * eR[k])
                    }
                }
            }

            // остаток эха: Винер по полосам
            var fe = [Double](repeating: 0, count: n), fy = [Double](repeating: 0, count: n)
            for i in 0..<n {
                for k in 0..<K {
                    let o = i * K + k
                    pe[o] = ER[o] * ER[o] + EI[o] * EI[o]
                    py[o] = YR[o] * YR[o] + YI[o] * YI[o]
                    pxA[o] = XR[o] * XR[o] + XI[o] * XI[o]
                    if k >= bLo && k < bHi { fe[i] += Double(pe[o]); fy[i] += Double(py[o]) }
                }
            }
            for i in 0..<n where farOn[f0 + i] && fe[i] < fy[i] {   // фильтр объяснил большую часть сигнала — это только эхо
                for k in 0..<K {
                    let o = i * K + k
                    laSum[k] += log(Double(pe[o]) / (Double(py[o]) + 1e-20) + 1e-20)
                    lbSum[k] += log(Double(pe[o]) / (Double(pxA[o]) + 1e-20) + 1e-20)
                }
                lCnt += 1
            }
            if lCnt > 50 {
                for k in 0..<K {
                    a[k] = Float(min(1, max(0.05, exp(laSum[k] / Double(lCnt)))))
                    b[k] = Float(min(1, max(0, exp(lbSum[k] / Double(lCnt)) * 0.5)))
                }
            } else {
                for k in 0..<K { a[k] = 0.3; b[k] = 0 }
            }
            var fsArr = [Double](repeating: 0, count: n), frs = [Double](repeating: 0, count: n)
            for i in 0..<n {
                for k in 0..<K {
                    let o = i * K + k
                    let R = a[k] * py[o] + b[k] * pxA[o]
                    acc[k] = max(R, 0.7 * acc[k])     // эхо в комнате тянется (реверберация) — держим оценку ~50 мс
                    Rs[o] = acc[k]
                    G[k] = min(1, max(0.05, 1 - 2 * Rs[o] / (pe[o] + 1e-20)))
                }
                for k in 0..<K { G2[k] = (G[(k - 1 + K) % K] + 2 * G[k] + G[(k + 1) % K]) / 4 }   // сглаживание по частоте
                for k in 0..<K {
                    let o = i * K + k
                    ER[o] *= G2[k]; EI[o] *= G2[k]
                    if k >= bLo && k < bHi { fsArr[i] += Double(ER[o] * ER[o] + EI[o] * EI[o]); frs[i] += Double(Rs[o]) }
                }
            }

            // микшер: мой голос есть, если он на 10 дБ над тишиной и сильнее оценки остатка эха
            for i in 0..<n {
                let f = f0 + i
                let near = fsArr[i] > noiseD * 10 && fsArr[i] > frs[i]
                var anyFar = false
                for j in max(0, f - 2)..<min(F, f + 3) where farOn[j] { anyFar = true; break }
                if near || !anyFar { cnt = hang } else { cnt -= 1 }
                let tg: Float = cnt > 0 ? 1 : 0.03          // глушим до −30 дБ, не в ноль — живой фон остаётся
                v += (tg - v) * (tg > v ? 0.6 : 0.18)
                let g = v
                for k in 0..<K { tmpR[k] = ER[i * K + k] * g; tmpI[k] = EI[i * K + k] * g }
                fft.inverse(tmpR, tmpI, outFrame)
                let s = f * hop - N
                let a0 = max(0, s), b0 = min(L, s + N)
                if b0 > a0 { for t in a0..<b0 { out.ptr[t] += outFrame[t - s] * win[t - s] } }
                let far = farOn[f]
                if far && !near { sumD += fd[f]; sumE += fe[i]; sumS += fsArr[i] }
                if g < 0.5 { muted += 1 }
                if far && near { dt += 1 }
            }
            f0 = f1
        }
        func db(_ x: Double) -> Double { (10 * log10(sumD / (x + 1e-20)) * 10).rounded() / 10 }
        if sumD > 0 { stats["erle_linear_db"] = db(sumE); stats["erle_total_db"] = db(sumS) }
        stats["far_share"] = (Double(farOn.filter { $0 }.count) / Double(F) * 1000).rounded() / 1000
        stats["muted_share"] = (Double(muted) / Double(F) * 1000).rounded() / 1000
        stats["double_talk_share"] = (Double(dt) / Double(F) * 1000).rounded() / 1000
        return stats
    }
}

// MARK: лёгкое шумоподавление (вместо ffmpeg afftdn nr=10)

/// x → out (той же длины). Шум — средний спектр самых тихих 15% кадров; усиление по полосам не ниже −10 дБ.
func denoise(_ x: MappedFloats, _ out: MappedFloats, sr: Int) {
    let L = min(x.count, out.count)
    let N = sr >= 32000 ? 1024 : 512, hop = N / 2, K = N / 2 + 1
    var win = [Float](repeating: 0, count: N)
    for i in 0..<N { win[i] = Float((0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(N))).squareRoot()) }
    let F = 1 + (L + N) / hop
    let fft = RealFFT(N)
    let fr = UnsafeMutablePointer<Float>.allocate(capacity: N), re = UnsafeMutablePointer<Float>.allocate(capacity: K), im = UnsafeMutablePointer<Float>.allocate(capacity: K)
    defer { fr.deallocate(); re.deallocate(); im.deallocate() }
    func load(_ f: Int) {
        let s = f * hop - N
        for j in 0..<N { let t = s + j; fr[j] = (t >= 0 && t < L) ? x.ptr[t] * win[j] : 0 }
        fft.forward(fr, re, im)
    }
    var energy = [Double](repeating: 0, count: F)
    for f in 0..<F { load(f); var e = 0.0; for k in 0..<K { e += Double(re[k] * re[k] + im[k] * im[k]) }; energy[f] = e }
    let pos = energy.filter { $0 > 0 }
    guard !pos.isEmpty else { out.ptr.update(from: x.ptr, count: L); return }
    let thr = percentile(pos, 15)
    var noise = [Double](repeating: 0, count: K)
    var cntN = 0
    for f in 0..<F where energy[f] > 0 && energy[f] <= thr {
        load(f); for k in 0..<K { noise[k] += Double(re[k] * re[k] + im[k] * im[k]) }; cntN += 1
    }
    for k in 0..<K { noise[k] /= Double(max(1, cntN)) }
    var gPrev = [Float](repeating: 1, count: K)
    for f in 0..<F {
        load(f)
        for k in 0..<K {
            let p = Double(re[k] * re[k] + im[k] * im[k]) + 1e-20
            let g = Float(max(0.316, 1 - 1.5 * noise[k] / p))
            let gs = g > gPrev[k] ? 0.5 * gPrev[k] + 0.5 * g : 0.7 * gPrev[k] + 0.3 * g   // без «булькания»
            gPrev[k] = gs
            re[k] *= gs; im[k] *= gs
        }
        fft.inverse(re, im, fr)
        let s = f * hop - N
        for j in 0..<N { let t = s + j; if t >= 0 && t < L { out.ptr[t] += fr[j] * win[j] } }
    }
}

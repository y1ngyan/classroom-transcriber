import Foundation
import Accelerate

/// 后排模式用的频谱降噪。
///
/// 为什么需要它：坐在后排用笔记本内置麦，实测 RMS 只有 0.004–0.006（约 -45 dBFS），
/// 人声被环境噪声压着。whisper 在这种信噪比下会退化成复读机（实测 18 分钟只出
/// 614 字，「换性状态」重复 22 次）。同一段音频先降噪再识别，句子结构就回来了
/// ——这是「后排也能用」的关键一步，不是音质修饰。
///
/// 做法：**频谱门限**（spectral gating）。短时傅里叶 → 逐频点估计噪声底 →
/// 按噪声占比压掉该频点 → 逆变换重叠相加。不引神经网络降噪：那要带模型文件、
/// 要 GPU、还要处理采样率，而这里只需要「把人声从稳态噪声里捞出来」。
///
/// 参数：512 点窗 / 50% 重叠（16kHz 下 32ms，覆盖语音基频与共振峰）；
/// 过减因子 2.0 偏保守——宁可留一点噪声，也不要把辅音削掉（削掉的辅音
/// 在识别上就是「字少了」）。
final class SpectralDenoiser {

    static let fftSize = 512
    static let hopSize = 256

    private let n = SpectralDenoiser.fftSize
    private let hop = SpectralDenoiser.hopSize
    /// 频点个数：n/2 + 1（含 Nyquist）
    private let bins = SpectralDenoiser.fftSize / 2 + 1
    /// vDSP 的 zrip 只处理前 n/2 个复数
    private let complexCount = SpectralDenoiser.fftSize / 2

    private let fftSetup: FFTSetup
    private let window: [Float]

    /// 实部/虚部用 C 指针：vDSP 要求地址稳定，Swift 数组的 `&array` 在这类
    /// 交叉调用里会被临时桥接，越界一次就是 SIGTRAP（2026-11-25 踩过：
    /// 数组按 n/2 分配、循环写到第 n/2+1 个 bin，进程直接 133）
    private let real: UnsafeMutablePointer<Float>
    private let imag: UnsafeMutablePointer<Float>
    private var noiseFloor: [Float]
    private var smoothedGain: [Float]
    private var overlap: [Float]

    private let oversubtraction: Float = 2.0
    private let gainFloor: Float = 0.08
    private let noiseDecay: Float = 0.98
    private let gainSmoothing: Float = 0.6

    init?() {
        guard let setup = vDSP_create_fftsetup(vDSP_Length(log2(Double(n))), FFTRadix(kFFTRadix2)) else {
            return nil
        }
        fftSetup = setup
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized,
                             count: n, isHalfWindow: false)
        real = .allocate(capacity: bins)
        imag = .allocate(capacity: bins)
        real.initialize(repeating: 0, count: bins)
        imag.initialize(repeating: 0, count: bins)
        noiseFloor = [Float](repeating: 1e-4, count: bins)
        smoothedGain = [Float](repeating: 1, count: bins)
        overlap = [Float](repeating: 0, count: n)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
        real.deallocate()
        imag.deallocate()
    }

    /// 流式用：上一块留下的上下文（n - hop 个样本），保证块与块之间不断裂
    private var context: [Float] = []

    /// 处理一块**长度是 hop 整数倍**的音频，输出等长样本。
    ///
    /// 为什么要这个方法：实时链路每次回调给 4096 帧（256ms），直接调
    /// `process` 会把每块尾巴不足一帧的样本丢掉——一秒丢 12 次，累计就是
    /// 「声音越来越短、时间戳全错」。这里把上一块的尾部当上下文接上，
    /// 输入 4096 + 上下文 256 = 4352，正好是 16 帧、输出 4096，长度对齐
    func processFrame(_ samples: [Float]) -> [Float] {
        let need = n - hop
        let input = context + samples
        guard input.count >= n else {
            context = input
            return []
        }
        let frames = (input.count - n) / hop + 1
        let usable = (frames - 1) * hop + n
        let out = process(Array(input.prefix(usable)))
        context = Array(input[(usable - need)..<usable])
        return out
    }

    /// 处理一整段 16kHz 单声道样本，返回接近同长度的结果
    func process(_ samples: [Float]) -> [Float] {
        guard samples.count >= n else { return samples }

        var output = [Float]()
        output.reserveCapacity(samples.count)

        var frame = [Float](repeating: 0, count: n)
        var frameOut = [Float](repeating: 0, count: n)
        var magnitudes = [Float](repeating: 0, count: bins)
        var phases = [Float](repeating: 0, count: bins)

        var position = 0
        while position + n <= samples.count {
            samples.withUnsafeBufferPointer { source in
                vDSP_vmul(source.baseAddress! + position, 1, window, 1, &frame, 1, vDSP_Length(n))
            }

            // ── 正变换 ──
            var split = DSPSplitComplex(realp: real, imagp: imag)
            frame.withUnsafeBufferPointer { pointer in
                pointer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: complexCount) { complex in
                    vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(complexCount))
                }
            }
            vDSP_fft_zrip(fftSetup, &split, 1, vDSP_Length(log2(Double(n))), FFTDirection(FFT_FORWARD))
            vDSP_zvabs(&split, 1, &magnitudes, 1, vDSP_Length(complexCount))
            vDSP_zvphas(&split, 1, &phases, 1, vDSP_Length(complexCount))
            // Nyquist 那一个 bin 由 zrip 打包进 DC，这里不单独处理
            magnitudes[complexCount] = 0
            phases[complexCount] = 0

            // ── 噪声底跟踪 ──
            for bin in 0..<complexCount {
                let magnitude = magnitudes[bin]
                if magnitude < noiseFloor[bin] {
                    noiseFloor[bin] = magnitude
                } else {
                    noiseFloor[bin] = noiseFloor[bin] * noiseDecay + magnitude * (1 - noiseDecay)
                }
            }

            // ── 逐频点增益 ──
            for bin in 0..<complexCount {
                let noise = noiseFloor[bin] * oversubtraction
                let ratio = magnitudes[bin] > 1e-9 ? noise / magnitudes[bin] : 1
                let target = max(gainFloor, min(1, 1 - ratio))
                smoothedGain[bin] = smoothedGain[bin] * gainSmoothing + target * (1 - gainSmoothing)
            }

            // ── 用增益重建复数谱 ──
            for bin in 0..<complexCount {
                let magnitude = magnitudes[bin] * smoothedGain[bin]
                real[bin] = magnitude * cos(phases[bin])
                imag[bin] = magnitude * sin(phases[bin])
            }

            // ── 逆变换 ──
            var inverse = DSPSplitComplex(realp: real, imagp: imag)
            vDSP_fft_zrip(fftSetup, &inverse, 1, vDSP_Length(log2(Double(n))), FFTDirection(FFT_INVERSE))
            frameOut.withUnsafeMutableBufferPointer { out in
                out.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: complexCount) { complex in
                    vDSP_ztoc(&inverse, 1, complex, 2, vDSP_Length(complexCount))
                }
            }

            // 缩放：打包后的实数逆变换等价因子是 1/n
            var scale = Float(1.0 / Double(n))
            vDSP_vsmul(frameOut, 1, &scale, &frameOut, 1, vDSP_Length(n))

            // ── 重叠相加 ──
            for index in 0..<n { overlap[index] += frameOut[index] }
            output.append(contentsOf: overlap[0..<hop])
            for index in 0..<(n - hop) { overlap[index] = overlap[index + hop] }
            for index in (n - hop)..<n { overlap[index] = 0 }

            position += hop
        }

        return output
    }
}

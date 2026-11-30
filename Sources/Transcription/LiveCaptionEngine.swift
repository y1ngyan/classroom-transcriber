import Foundation
import AVFoundation
import Speech

/// 字幕档：为悬浮字幕单独跑一条**低延迟**识别链路。
///
/// 为什么不复用 whisper 那条：whisper 是「攒满 10 秒窗再解码」，物理延迟
/// 就在 13 秒左右；要跟上老师语速只能换流式引擎。Apple 的
/// `SFSpeechRecognizer` 带 `shouldReportPartialResults`，能逐词吐中间结果。
///
/// 为什么另起一个 AVAudioEngine 而不是在主链路里加一路：主链路的
/// `MicTap.Output` 是二选一（analyzer / window），改它要动 whisper 那条
/// 已经验证过的路径。这里自己开一个引擎、自己装 tap——macOS 允许同一只
/// 输入设备被多个客户端同时采集，两条链路互不影响。
///
/// 代价：多一份 CPU（系统识别的开销远小于 whisper），以及字幕的准确率
/// 低于 whisper——所以字幕只上岛，**不写进正文**。
@MainActor
final class LiveCaptionEngine {

    /// 中间结果。每次调用都是**整句到目前为止**的文本，不是增量
    var onPartial: ((String) -> Void)?

    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?

    private(set) var isRunning = false

    func start(locale: String = "zh-CN") {
        guard !isRunning else { return }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)),
              recognizer.isAvailable else {
            return
        }
        self.recognizer = recognizer

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // 不强制设备端：中文的离线模型不一定装了，强制会直接失败
        request.requiresOnDeviceRecognition = false
        self.request = request

        task = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            guard let result else { return }
            let text = result.bestTranscription.formattedString
            Task { @MainActor in
                self?.onPartial?(text)
            }
        }

        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            request.append(buffer)
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            self.task?.cancel()
            self.task = nil
            self.request = nil
            return
        }
        self.engine = engine
        isRunning = true
    }

    func stop() {
        guard isRunning else { return }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
        isRunning = false
    }
}

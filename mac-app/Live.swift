// 話している間の、途中の文字。録音中のファイルを横から読んで、Mac 標準の音声認識（Mac の中だけで動く）に渡す。
// 見せるためだけのもので、貼る文には使わない。ここが失敗しても、録音と文字起こしには響かない。
import AVFoundation
import Speech

final class LiveText: Sendable {
    private let work: Task<Void, Never>

    /// url は録音中の WAV（16kHz・1ch・16bit）。update には、そこまでの全文を渡す。
    init(_ url: URL, update: @escaping @MainActor (String) -> Void) {
        work = Task.detached(priority: .userInitiated) { try? await Self.run(url, update) }
    }

    func stop() { work.cancel() }

    private static func run(_ url: URL, _ update: @escaping @MainActor (String) -> Void) async throws {
        // 日本語の認識データが入っていなければ何もしない（ダウンロードしない）
        guard await japaneseInstalled(), !Task.isCancelled,
              let recorded = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)
        else { return }
        let transcriber = SpeechTranscriber(locale: Locale(identifier: "ja_JP"), transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        guard await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: recorded) == recorded,
              !Task.isCancelled
        else { return }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (input, feed) = AsyncStream<AnalyzerInput>.makeStream()
        let showing = Task {
            var fixed = ""
            for try await result in transcriber.results {
                let part = String(result.text.characters)
                if result.isFinal { fixed += part }
                let text = result.isFinal ? fixed : fixed + part
                if !Task.isCancelled { await update(text) }
            }
        }
        do {
            try await analyzer.start(inputSequence: input)
            if !Task.isCancelled {
                try await followRecording(url) { bytes in
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: recorded, frameCapacity: AVAudioFrameCount(bytes.count / 2)),
                          let samples = buffer.int16ChannelData else { return }
                    buffer.frameLength = buffer.frameCapacity
                    _ = bytes.withUnsafeBytes { memcpy(samples[0], $0.baseAddress!, bytes.count) }
                    feed.yield(AnalyzerInput(buffer: buffer))
                }
            }
        } catch {} // 止められたとき（話し終わり）も、ここへ来る
        showing.cancel()
        feed.finish()
        await analyzer.cancelAndFinishNow()
    }
}

/// 録音中の WAV（16kHz・1ch・16bit）の、音の部分だけを読み続ける。止められるまで戻らない。
/// send には、偶数バイト（16bit の整数の並び）を渡す。
func followRecording(_ url: URL, send: (Data) -> Void) async throws {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var offset: UInt64?
    while true {
        if offset == nil { // 音の始まりは、見出しの "data" と大きさ（4バイト）の後ろ
            try file.seek(toOffset: 0)
            let head = try file.read(upToCount: 8192) ?? Data()
            if let mark = head.range(of: Data("data".utf8)), mark.upperBound + 4 <= head.count { offset = UInt64(mark.upperBound + 4) }
        }
        if let start = offset {
            try file.seek(toOffset: start)
            let bytes = try file.read(upToCount: 64000) ?? Data()
            let whole = bytes.count / 2 * 2
            if whole > 0 {
                offset = start + UInt64(whole)
                send(bytes.prefix(whole))
            }
        }
        try await Task.sleep(for: .milliseconds(100))
    }
}

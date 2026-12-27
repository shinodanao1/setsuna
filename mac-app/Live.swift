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

/// RIFF/WAVE のチャンクをたどり、"data" チャンクの音データ開始位置を返す。不正なら nil。
func wavDataOffset(in data: Data) -> UInt64? {
    data.withUnsafeBytes { raw in
        guard raw.count >= 12,
              raw[0] == 0x52, raw[1] == 0x49, raw[2] == 0x46, raw[3] == 0x46, // "RIFF"
              raw[8] == 0x57, raw[9] == 0x41, raw[10] == 0x56, raw[11] == 0x45 // "WAVE"
        else { return nil }
        var pos = 12
        while pos + 8 <= raw.count {
            if raw[pos] == 0x64 && raw[pos + 1] == 0x61 && raw[pos + 2] == 0x74 && raw[pos + 3] == 0x61 { // "data"
                return UInt64(pos + 8)
            }
            let size = UInt64(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: pos + 4, as: UInt32.self)))
            let next = UInt64(pos) + 8 + size + (size & 1)
            guard next <= UInt64(raw.count) else { return nil }
            pos = Int(next)
        }
        return nil
    }
}

/// 録音中の WAV（16kHz・1ch・16bit）の、音の部分だけを読み続ける。止められるまで戻らない。
/// send には、偶数バイト（16bit の整数の並び）を渡す。
func followRecording(_ url: URL, send: (Data) -> Void) async throws {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var offset: UInt64?
    while true {
        if offset == nil { // 音の始まりは、RIFF/WAVE チャンクをたどった "data" の後ろ
            try file.seek(toOffset: 0)
            let head = try file.read(upToCount: 8192) ?? Data()
            offset = wavDataOffset(in: head)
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

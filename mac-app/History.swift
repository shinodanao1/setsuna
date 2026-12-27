// 話した内容の記録（既定はオフ）。この Mac の中だけに置き、30日で消す。
// 1回ごとに、<日時-短いID>.json（文など）と同じ名前の .flac（声）を作る。置き場所は引数で受け取る（テストでは一時フォルダ）。
// 消すのは、この形の名前のファイルだけ。話した文は、ほかの記録（OSLog）に出さない。
import AVFoundation

struct History: Sendable {
    static let keepDays = 30

    struct Entry: Codable, Equatable {
        var version = 1
        var date: Date
        var seconds: Double
        var engine: String
        var partial: Bool
        var raw: String   // 直す前の文
        var text: String  // 貼った文
        var live: String  // 途中の文字の最後
        var wrong = false // 「今のは間違い」の印
    }

    let folder: URL

    /// 声と文を残し、付けた名前を返す。失敗したら、書きかけを残さない。
    func save(_ entry: Entry, audio: URL) throws -> String {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var directory = folder
        try directory.setResourceValues(values)
        prune(now: entry.date)
        let name = Self.stamp().string(from: entry.date) + "-" + UUID().uuidString.prefix(8).lowercased()
        do {
            try writeFLAC(audio, to: url(name, "flac"))
            try write(entry, name)
        } catch {
            remove(name)
            throw error
        }
        return name
    }

    /// 「今のは間違い」の印を付ける。記録が無ければ false。
    func markWrong(_ name: String) -> Bool {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url(name, "json")),
              var entry = try? decoder.decode(Entry.self, from: data) else { return false }
        entry.wrong = true
        return (try? write(entry, name)) != nil
    }

    /// 30日を過ぎた記録を消す。日時はファイル名で見る。
    func prune(now: Date = Date()) {
        let oldest = now.addingTimeInterval(-Double(Self.keepDays) * 24 * 3600)
        removeFiles { $0 < oldest }
    }

    /// 記録を全部消す。
    func clear() {
        removeFiles { _ in true }
    }

    private static func stamp() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }

    private func url(_ name: String, _ type: String) -> URL { folder.appendingPathComponent(name + "." + type) }

    private func remove(_ name: String) {
        for type in ["json", "flac"] { try? FileManager.default.removeItem(at: url(name, type)) }
    }

    /// 自分が作った名前の形のファイルのうち、日時が条件に合う物を消す。
    private func removeFiles(where matches: (Date) -> Bool) {
        let stamp = Self.stamp()
        for file in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where file.wholeMatch(of: #/[0-9]{8}-[0-9]{6}-[0-9a-f]{8}\.(json|flac)/#) != nil {
            if let date = stamp.date(from: String(file.prefix(15))), matches(date) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(file))
            }
        }
    }

    private func write(_ entry: Entry, _ name: String) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let file = url(name, "json")
        try encoder.encode(entry).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// 録音（wav）を、小さくなる flac にして写す。音は変わらない。
    private func writeFLAC(_ source: URL, to target: URL) throws {
        let input = try AVAudioFile(forReading: source)
        let format = input.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000) else { throw CocoaError(.fileWriteUnknown) }
        // 中身が入る前から、本人だけが読めるようにする
        guard FileManager.default.createFile(atPath: target.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: format.sampleRate,
                                       AVNumberOfChannelsKey: format.channelCount, AVLinearPCMBitDepthKey: 16]
        let output = try AVAudioFile(forWriting: target, settings: settings,
                                     commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        defer { output.close() }
        while input.framePosition < input.length {
            try input.read(into: buffer)
            if buffer.frameLength == 0 { break }
            try output.write(from: buffer)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }
}

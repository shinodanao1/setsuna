// 文字起こし。自前のエンジンを箱の中で動かし、だめなら Mac 標準の認識を使う。録音を開く所もここ。
import AVFoundation
import Security
import Speech

/// シンボリックリンクを解いた実パス。箱の規則は実パスで照合される。
/// （URL.resolvingSymlinksInPath は /private を外すので使えない）
func realPath(_ path: String) -> String {
    guard let p = realpath(path, nil) else { return path }
    defer { free(p) }
    return String(cString: p)
}

// MARK: - 文字起こし

enum Outcome {
    case text(String, raw: String, engine: String, partial: Bool = false) // raw は直す前の文
    case silent
    case failed
}

/// 録音を1回だけ読んで、長さ・無音か（短すぎる、またはほぼ無音）・エンジンに渡す float32 の生データを返す。
/// 読めないファイルは nil。生データは 16kHz モノラルのときだけ作り、無音なら返さない。
func readAudio(_ url: URL) -> (silent: Bool, seconds: Double, pcm: Data?)? {
    guard let file = try? AVAudioFile(forReading: url) else { return nil }
    let format = file.processingFormat
    let seconds = Double(file.length) / format.sampleRate
    if seconds < minSeconds { return (true, seconds, nil) }
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, // 0.1 秒ずつ
                                        frameCapacity: AVAudioFrameCount(format.sampleRate / 10)) else { return nil }
    let maxPCMBytes = Int(maxSeconds + 60) * 16000 * MemoryLayout<Float>.size // 異常に巨大なファイルでのメモリ爆発を防ぐ（約 6 分上限）
    var pcm = format.sampleRate == 16000 && format.channelCount == 1 && seconds <= maxSeconds + 60 ? Data() : nil
    var loud = 0
    while file.framePosition < file.length {
        guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0,
              let samples = buffer.floatChannelData?[0] else {
            // 途中で読めなくなっても、声があると分かっていれば、Mac 標準の認識に回す
            return loud >= minLoudSteps ? (false, seconds, nil) : nil
        }
        let n = Int(buffer.frameLength)
        let power = (0..<n).reduce(Float(0)) { $0 + samples[$1] * samples[$1] } / Float(n)
        if power.squareRoot() >= silenceRMS { loud += 1 }
        if pcm != nil {
            if (pcm?.count ?? 0) + n * MemoryLayout<Float>.size > maxPCMBytes {
                pcm = nil
            } else {
                pcm?.append(UnsafeBufferPointer(start: samples, count: n))
            }
        }
    }
    let silent = loud < minLoudSteps
    return (silent, seconds, silent ? nil : pcm)
}

/// words.txt の、エンジンに渡す単語と直し方。録音を始めるときに1回読むので、保存すれば次の録音から効く。
func savedWords() -> (words: [String], fixer: Fixer) {
    let saved = parseWords(wordsText())
    return (saved.words, Fixer(saved.fixes))
}

func wordsText() -> String { (try? String(contentsOfFile: supportPath + "/words.txt", encoding: .utf8)) ?? "" }

/// 置いてあるアプリの中身（エンジンと箱の規則を含む）が、動いている自分と同じ署名のままなら、その場所。
/// 差し替えられていれば nil。確かめた物と使う物がずれないよう、中身は必ずこの場所から読む（Bundle.main は使わない）。
func verifiedContents() -> URL? {
    var me: SecCode?, installed: SecStaticCode?, requirement: SecRequirement?, path: CFURL?
    guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
          SecCodeCopyStaticCode(me, [], &installed) == errSecSuccess, let installed,
          SecCodeCopyDesignatedRequirement(installed, [], &requirement) == errSecSuccess, let requirement,
          SecCodeCheckValidity(me, [], requirement) == errSecSuccess,
          SecCodeCopyPath(installed, [], &path) == errSecSuccess, let path else { return nil }
    let flags = SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate)
    guard SecStaticCodeCheckValidity(installed, flags, requirement) == errSecSuccess else { return nil }
    return (path as URL).appending(path: "Contents")
}

/// 子プロセスを起動する。Setsuna の許可（マイク・⌘V）は引き継がせない。
/// 引き継ぎを切る関数は非公開なので名前で探す。無ければ起動しない（Mac 標準の認識に回る）。
func spawnWithoutPermissions(_ arguments: [String], input: Int32, output: Int32) -> pid_t? {
    typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
    let anyImage = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
    guard let symbol = dlsym(anyImage, "responsibility_spawnattrs_setdisclaim") else { return nil }
    var attributes: posix_spawnattr_t?
    var files: posix_spawn_file_actions_t?
    guard posix_spawnattr_init(&attributes) == 0 else { return nil }
    defer { posix_spawnattr_destroy(&attributes) }
    guard posix_spawn_file_actions_init(&files) == 0 else { return nil }
    defer { posix_spawn_file_actions_destroy(&files) }
    var outFD = output
    var savedOut: Int32 = -1
    if outFD == 0 {
        savedOut = fcntl(outFD, F_DUPFD_CLOEXEC, 3)
        guard savedOut >= 0 else { return nil }
        outFD = savedOut
    }
    defer { if savedOut >= 0 { close(savedOut) } }
    guard unsafeBitCast(symbol, to: Disclaim.self)(&attributes, 1) == 0,
          posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0, // 下の3つ以外は渡さない
          posix_spawn_file_actions_adddup2(&files, input, 0) == 0,
          posix_spawn_file_actions_adddup2(&files, outFD, 1) == 0,
          posix_spawn_file_actions_addopen(&files, 2, "/dev/null", O_WRONLY, 0) == 0 else { return nil }
    var argv = arguments.map { strdup($0) } + [nil]
    var environment = [strdup("HOME=" + NSHomeDirectory()), nil]
    defer { (argv + environment).forEach { free($0) } }
    var pid: pid_t = 0
    return posix_spawn(&pid, arguments[0], &files, &attributes, &argv, &environment) == 0 ? pid : nil
}

/// 箱（engine.sb）の中で動く文字起こしエンジン1回分。作った時点でモデルを読み始め、音声が届くのを待つ。
/// warmup なら、音声を待たずに GPU の作り置きだけ作って終わる。
final class Engine: @unchecked Sendable { // status と following は lock の中、sent と closed は writing の中でしか触らない
    private let pid: pid_t
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private let exited = DispatchGroup()
    private var status: Int32? // 終わったあとの waitpid の値
    private var following: Task<Void, Never>? // 録音中のファイルを読む係
    private let writing = DispatchQueue(label: "local.setsuna.engine-input") // 音声は、順に1つずつ渡す
    private var sent = 0       // もう渡したバイト数
    private var closed = false // 最後まで渡したか

    /// エンジン・モデル・箱のどれかが無いか、アプリの中身が書き換えられていれば nil。
    init?(words: [String], warmup: Bool = false) {
        let chosen = modelsPath + "/" + modelName // 途中でメニューが変わっても、この回は同じモデル
        guard isRegularFile(chosen), let contents = verifiedContents() else { return nil }
        // GPU の作り置きを置く場所。箱の中で書けるのはここだけなので、起動前に作っておく
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let len = confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, buffer.count)
        guard len > 0, len <= buffer.count else { return nil }
        let cache = realPath(String(cString: buffer)) + "/local.setsuna.engine"
        try? FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let path = realPath(contents.path + "/MacOS/setsuna-engine"), model = realPath(chosen)
        let arguments = ["/usr/bin/sandbox-exec",
                         "-D", "ENGINE=\(path)", "-D", "MODEL=\(model)", "-D", "CACHE=\(cache)",
                         "-f", contents.path + "/Resources/engine.sb", path] + (warmup ? ["--warmup", model] : [model] + words)
        guard let child = spawnWithoutPermissions(arguments, input: input.fileHandleForReading.fileDescriptor,
                                                  output: output.fileHandleForWriting.fileDescriptor)
        else { return nil }
        pid = child
        // 子に渡した側を閉じる（閉じないと、子が終わっても読み書きが終わらない）
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) // 子が先に死んでも巻き込まれない
        DispatchQueue.global().async(group: exited) { [self] in
            var info = siginfo_t()
            while waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT) != 0, errno == EINTR {}
            lock.withLock { // 回収と stop() が重なって、別のプロセスを止めないように
                var value: Int32 = -1
                waitpid(child, &value, 0)
                status = value
            }
        }
    }

    /// 話している間から、録音中のファイルの音声を渡し始める（長い話を、話し終わる前から文字にしていくため）。
    func follow(_ url: URL) {
        let task = Task.detached(priority: .userInitiated) { [self] in
            _ = try? await followRecording(url) { bytes in
                let samples: [Float] = bytes.withUnsafeBytes { raw in // AVAudioFile と同じ値になる
                    (0 ..< raw.count / 2).map { i in
                        Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
                    }
                }
                writing.async { [self] in
                    if !closed { write(samples.withUnsafeBytes { Data($0) }) }
                }
            }
        }
        lock.withLock { following = task }
    }

    /// エンジンが先に死んでいれば、書き込みは失敗するだけ。
    private func write(_ data: Data) {
        try? input.fileHandleForWriting.write(contentsOf: data)
        sent += data.count
    }

    /// 音声の全体を受け取り、まだ渡していない分だけを渡して、結果を待つ。partial は、聞き取れずに飛ばした所があるとき true。
    /// 時間切れ（30秒＋録音の長さ）なら強制終了するので、必ず戻る。
    func transcribe(_ pcm: Data, seconds: Double) async -> (text: String, partial: Bool)? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let timeout = DispatchWorkItem { self.stop() }
                DispatchQueue.global().asyncAfter(deadline: .now() + 30 + seconds, execute: timeout)
                self.lock.withLock { self.following }?.cancel()
                self.writing.async {
                    self.closed = true
                    self.write(pcm.dropFirst(self.sent))
                    try? self.input.fileHandleForWriting.close()
                }
                var data = Data()
                while let part = try? self.output.fileHandleForReading.read(upToCount: 65536), !part.isEmpty {
                    data.append(part)
                    if data.count > maxAnswerBytes { self.stop(); break }
                }
                self.exited.wait()
                timeout.cancel()
                let status = self.lock.withLock { self.status }
                let partial = status == 3 << 8 // 終了コード3は、飛ばした所があるとき。全部飛ばせば文は空（engine.c）
                let ok = (status == 0 || partial) && data.count <= maxAnswerBytes
                continuation.resume(returning: ok ? (String(decoding: data, as: UTF8.self), partial) : nil)
            }
        }
    }

    func stop() {
        lock.withLock {
            following?.cancel()
            if status == nil { _ = kill(pid, SIGKILL) }
        }
    }
}

/// Mac 標準の音声認識。時間切れ（15秒＋録音の長さ）なら打ち切って nil を返す。
@MainActor
func transcribeBuiltin(_ url: URL, seconds: Double) async -> String? {
    var analyzer: SpeechAnalyzer?
    var done = false
    let limit = Task<Void, Never> { try? await Task.sleep(for: .seconds(15 + seconds)) }
    return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            func finish(_ text: String?) {
                if done { return }
                done = true
                limit.cancel() // 時間切れを待つ Task を残さない
                continuation.resume(returning: text)
            }
            let work = Task {
                finish(await recognize(url) { new in
                    if done || Task.isCancelled {
                        Task { await new.cancelAndFinishNow() }
                    } else {
                        analyzer = new
                    }
                })
            }
            Task {
                await limit.value
                if done { return }
                finish(nil) // 打ち切りの後始末が終わらなくても、先に戻る
                work.cancel()
                await analyzer?.cancelAndFinishNow()
            }
        }
    } onCancel: {
        limit.cancel() // 取り消されたら、時間切れと同じに打ち切る
    }
}

/// Mac 標準の認識の、日本語のデータが入っているか。
func japaneseInstalled() async -> Bool {
    await SpeechTranscriber.installedLocales.contains { $0.identifier(.bcp47) == "ja-JP" }
}

/// 日本語の認識データが入っていなければ使わない（ダウンロードしない）。
func recognize(_ url: URL, started: @MainActor (SpeechAnalyzer) -> Void) async -> String? {
    guard await japaneseInstalled(), !Task.isCancelled else { return nil } // 待つ間に取り消されたら始めない
    do {
        let file = try AVAudioFile(forReading: url)
        let transcriber = SpeechTranscriber(locale: Locale(identifier: "ja_JP"), preset: .transcription)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        await started(analyzer)
        async let result: String = {
            var text = ""
            for try await r in transcriber.results where r.isFinal { text += String(r.text.characters) }
            return text
        }()
        if let end = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: end)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await result
    } catch {
        return nil
    }
}

/// engine は録音を始めたときに起動したもの、words はそれに渡した単語。使わなかった場合も、ここで止める。
func transcribe(_ url: URL, engine: Engine?, words: [String], fixer: Fixer, dropFillers: Bool) async -> Outcome {
    defer { engine?.stop() }
    let wav = realPath(url.path)
    guard let audio = readAudio(URL(fileURLWithPath: wav)) else { return .failed }
    if audio.silent { return .silent }
    func raw(_ s: String?) -> String { (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    func clean(_ s: String?) -> String? {
        // 改行や制御文字は空白にする（ターミナルなどへ貼ったとき、そのまま実行や送信にならないように）
        var t = fixer.apply(to: s ?? "").components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        if dropFillers { t = withoutFillers(t) }
        return t.contains { $0.isLetter || $0.isNumber } ? t : nil // 「。」だけなどは結果なしとみなす
    }
    var doubtful: Outcome?
    var rest: Outcome? // エンジンの文から、日本語でも英語でもない文字を取り除いた残り
    var noVoice = false // エンジンの結果からは、声が無かったと思えるか
    var broken = engine != nil && audio.pcm != nil // エンジンが途中で失敗したか
    if let engine, let pcm = audio.pcm, let result = await engine.transcribe(pcm, seconds: audio.seconds) {
        broken = false
        let kept = withoutForeign(result.text)
        if kept != result.text {
            // 日本語を指定していても、短い声などを韓国語やロシア語で書くことがある。その文は使わず、Mac 標準の認識で聞き直す。
            // 聞き直せないときだけ、日本語の残りを「一部だけ」として出す（長い話を丸ごと失わないように）
            if hasJapanese(kept), let t = clean(kept) { rest = .text(t, raw: raw(kept), engine: "engine", partial: true) }
        } else if let t = clean(result.text) {
            let outcome = Outcome.text(t, raw: raw(result.text), engine: "engine", partial: result.partial)
            // かなの無い「TypeScript或。」のような文は、漢字が本物かを Mac 標準の認識で確かめる
            let mixed = result.text.range(of: "[A-Za-z]", options: .regularExpression) != nil
                && result.text.range(of: "[ぁ-ゖァ-ヺ]", options: .regularExpression) == nil
            if hasJapanese(result.text), !mixed { return outcome }
            doubtful = outcome
        } else {
            noVoice = true // 使える文が1つも無い。全部飛ばした回（雑音で同じ言葉を繰り返したときなど）も同じ
        }
        if !hasJapanese(kept), mentions(words, in: kept) { noVoice = true }
    }
    // 声の無い録音から、エンジンは話していない外国語を作ることがある（渡した単語を並べた「Vercel, Vercel, …」など）。
    // 日本語が1文字も無ければ Mac 標準の認識でも聞き、そちらも何も聞こえず、エンジンの文が渡した単語なら、声は無かったとみなす（「OK」だけの一言は残す）。
    if Task.isCancelled { return .failed } // 取り消した回は、ここから先を待たない（結果は使わない）
    let builtin = await transcribeBuiltin(URL(fileURLWithPath: wav), seconds: audio.seconds)
    guard let builtin else { return doubtful ?? rest ?? .failed } // 確かめられなかった
    // エンジンが失敗した回は、声が無かったとは言い切れない。やり直せるように、失敗として録音を残す
    let nothing: Outcome = broken ? .failed : .silent
    guard let t = clean(builtin) else { return noVoice ? .silent : doubtful ?? rest ?? nothing }
    // Mac 標準は、雑音も「Hi」も「はい。」と聞く。エンジンも声を聞いていないときだけ、雑音とみなす
    // 「は。」のような1文字だけの文は、エンジンが失敗した回でも捨てる（話した言葉としては役に立たない）
    if engine != nil, isLoneKana(builtin) { return noVoice ? .silent : doubtful ?? rest ?? nothing }
    if noVoice, builtin.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines)) == "はい" { return .silent }
    // 「はい」を「Hi!」、「ううん」を「Vercel」のように、エンジンが短い返事を外国語で書いたときは、Mac 標準のほうを使う
    if case .text(_, let heard, _, _)? = doubtful, prefersBuiltin(builtin, over: heard, words: words) {
        return .text(t, raw: raw(builtin), engine: "builtin")
    }
    if case .text(_, let heard, let engine, let partial)? = doubtful {
        let kept = withoutStrayKanji(heard, builtin: builtin)
        if kept != heard, let t = clean(kept) { return .text(t, raw: raw(kept), engine: engine, partial: partial) }
    }
    return doubtful ?? .text(t, raw: raw(builtin), engine: "builtin")
}

/// macOS の音声部品の一覧を先に読んでおく（マイクは開かない）。
/// 起動してから最初の1回は、この一覧を待って録音の始まりが3秒ほど遅れることがある。
func warmUpAudio() {
    let began = CFAbsoluteTimeGetCurrent()
    var anything = AudioComponentDescription()
    _ = AudioComponentFindNext(nil, &anything)
    timing.info("音声部品の先読み \(CFAbsoluteTimeGetCurrent() - began, format: .fixed(precision: 2)) 秒")
}

/// マイクを開いて録音を始める。開くまで待たされるので、画面を止めないよう裏で呼ぶ。
func openMicrophone(in folder: URL) -> AVAudioRecorder? {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
    ]
    // 一時フォルダは OS の掃除で消えることがあるので、毎回作り直す
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    guard let new = try? AVAudioRecorder(url: folder.appendingPathComponent(UUID().uuidString + ".wav"), settings: settings)
    else { return nil }
    new.isMeteringEnabled = true
    if new.record(forDuration: maxSeconds) { return new }
    new.deleteRecording()
    return nil
}

/// 裏で開いた・止める録音を、画面側と受け渡すための入れ物（同時には触らない）。
struct Opened: @unchecked Sendable { let recorder: AVAudioRecorder? }

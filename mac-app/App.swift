// 常駐する画面側。メニュー・話すキー・録音の流れ・貼り付け。
import AVFoundation
import AppKit
import Carbon.HIToolbox

// MARK: - 常駐アプリ

@MainActor
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, AVAudioRecorderDelegate {
    enum State { case idle, starting, recording, transcribing }

    private var state = State.idle
    private var startedAt: EventTime = 0 // 録音が実際に始まった時刻
    private var recorder: AVAudioRecorder?
    private var opening: Task<Engine?, Never>? // 録音と同時に起動するエンジン
    private var engine: Engine? // 起動できたエンジン。途中で終了するときに止める
    private var words: [String] = [] // 録音を始めたときに読んだ、エンジンに渡す単語
    private var warmup: Engine?
    private var modelChecks: [String: Task<Void, Never>] = [:] // 表と同じ中身かを調べる係（ファイルごとに1回）
    private var checkedFiles: [String: Bool] = [:]             // 調べ終えた結果
    private var modelChoice = 0 // モデルを選ぶたびに増やす番号。待っている間に選び直したら、前の選択は捨てる
    private var sigterm: DispatchSourceSignal?
    private var lastText: String?
    private var fixer = Fixer([:]) // 録音を始めたときに読んだ、words.txt の直し方
    private let history = History(folder: URL(fileURLWithPath: supportPath + "/history", isDirectory: true))
    private let historyQueue = DispatchQueue(label: "local.setsuna.history") // 記録の読み書きは、順に1つずつ
    private var lastRecord: (name: String, wrong: Bool)? // 直近の回の記録。残さなかった回は nil
    private var historyGeneration = 0 // 記録を消したあとに遅れて終わる保存が、lastRecord を戻さないように
    private var turn = 0              // 何回目の録音か
    private var secureSeen = false    // この回に、パスワードの入力中を見たか
    private var liveWords = ""        // この回の、途中の文字の最後
    private var live: LiveText? // 話している間の、途中の文字
    private let settings = UserDefaults.standard // autoPaste・sound・liveText・talkKey
    private var hotKeyRef: EventHotKeyRef?
    private var stopKeys: [HotKeyID: [EventHotKeyRef]] = [:] // 要る間だけ登録する Enter と Esc
    private var heldKeys: [HotKeyID: Task<Void, Never>] = [:] // まだ押されているキーと、離したことが届かないときの後始末
    private var transcription: Task<Outcome, Never>? // 取り消せるように持つ
    private let clipboard = ClipboardKeeper()
    private var failed = FailedKeep() // 文字にできなかった回の録音
    private var booking = Booking()   // 文字起こし中に押された、次の録音
    private var lastNotice: String?   // 直近に出した知らせ。続けて録音するときに添える
    private var silence = SilenceWatch()
    private var bookedAt: Double?     // 押したまま始まった予約の録音の、押した時刻
    private var failedTimer: Timer?
    private var retrying = false
    private var learning = false // 覚える窓が出ているか
    private var keyName: String { talkKeys[talkKey].name }
    private var talkKey: Int {
        let saved = settings.integer(forKey: "talkKey")
        return talkKeys.indices.contains(saved) ? saved : 0
    }
    private var chatStyleMode: ChatStyleMode {
        settings.string(forKey: "chatStyleMode").flatMap(ChatStyleMode.init(rawValue:)) ?? .off
    }
    private var autoSendMode: AutoSendMode {
        settings.string(forKey: "autoSendMode").flatMap(AutoSendMode.init(rawValue:)) ?? .off
    }
    private var item: NSStatusItem!
    private let hud = HUD()
    private var ticker: Timer?   // 録音中の表示を動かす
    private var released = false // 録音を始めたキーが、もう離されたか
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("local.setsuna", isDirectory: true)

    func applicationDidFinishLaunching(_ notification: Notification) {
        umask(0o077) // 録音ファイルは本人だけが読める
        removeRecordings()
        try? FileManager.default.createDirectory(atPath: supportPath, withIntermediateDirectories: true) // 単語の一覧を置く所
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportPath) // 導入のときに作った分も
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self // 中身は開くたびに menuNeedsUpdate で作る
        item.menu = menu
        if settings.object(forKey: "chatStyleMode") == nil, settings.bool(forKey: "chatStyle") {
            settings.set(ChatStyleMode.chatOnly.rawValue, forKey: "chatStyleMode")
        }
        settings.register(defaults: ["autoPaste": true, "sound": true, "liveText": true, "dropFillers": true,
                                     "chatStyleMode": ChatStyleMode.off.rawValue,
                                     "autoSendMode": AutoSendMode.off.rawValue, "history": false])
        let history = history
        let prune: @Sendable () -> Void = { [historyQueue] in historyQueue.async { history.prune() } }
        prune() // オフにしたあとの分も、30日で消す。動かし続けていても消えるよう、6時間ごとにも見る
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in prune() }
        setState(.idle)
        installEditMenu()
        // スリープ中に期限が過ぎた録音は、起きてすぐ消す
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { (NSApp.delegate as? App)?.expireFailed() }
        }
        settings.register(defaults: ["restoreClipboard": true])

        // SIGTERM（ログアウトや入れ替え）でも、録音の一時ファイルとエンジンを片づけてから終わる
        Darwin.signal(SIGTERM, SIG_IGN)
        sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigterm?.setEventHandler { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        sigterm?.resume()

        Task.detached(priority: .userInitiated) { warmUpAudio() }

        let status = installHotKeyHandler()
        let ready = status == noErr && useKey(talkKey)
        if !ready { signalKeyTaken(keyName) }

        warmUpEngine(ready: ready)
    }

    /// GPU の作り置きが無い初回は20秒ほどかかるので、先に作っておく。「話せます」と出すのは、できてから
    private func warmUpEngine(ready: Bool) {
        warmup?.stop()
        let engine = Engine(words: [], warmup: true), name = modelName
        warmup = engine
        Task {
            // 作り置きが無い初回は長くかかるので、打ち切りを長くする（時間切れを「動かない」と取り違えない）。
            // 終了コード 0 なら結果は空の文字で返り、モデルを開けないときなどは nil
            let works = await engine?.transcribe(Data(), seconds: 90) != nil
            let builtin = works ? true : await japaneseInstalled()
            guard ready, state == .idle, warmup === engine else { return } // 途中で別のモデルに替えた分は出さない
            let notice = startNotice(key: keyName, engine: works,
                                     model: FileManager.default.fileExists(atPath: modelsPath + "/" + name),
                                     intact: works || verifiedContents() != nil, builtin: builtin,
                                     chosen: name != defaultModel, others: !modelNames(in: modelsPath).isEmpty)
            hud.show(.message(notice.text, detail: notice.detail, symbol: works ? "mic.fill" : "exclamationmark.triangle.fill"),
                     seconds: works ? 2.5 : 10)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopKeys.values.joined().forEach { UnregisterEventHotKey($0) }
        updateFailed(.quit)
        clipboard.restoreNow() // 戻す前に終わると、コピーしてあった物が失われる
        live?.stop()
        live = nil
        transcription?.cancel()
        transcription = nil
        opening?.cancel()
        opening = nil
        recorder?.stop()
        engine?.stop()
        warmup?.stop()
        historyQueue.sync {} // 記録を残している途中なら、終わるまで待つ
        removeRecordings()
    }

    private func removeRecordings() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func setState(_ new: State) {
        state = new
        let (symbol, label) = switch new {
        case .idle: ("mic", "待機")
        case .starting: ("mic.fill", "準備中")
        case .recording: ("record.circle.fill", "録音中")
        case .transcribing: ("ellipsis.circle", "文字起こし中")
        }
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        ticker?.invalidate()
        ticker = nil
        updateStopKeys()
        switch new {
        case .idle: break // 結果の表示は signal が出す
        case .starting: hud.show(.starting)
        case .recording:
            hud.show(.recording)
            var ticks = 0
            let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.showLevel()
                    if IsSecureEventInputEnabled() { // パスワードの欄へ移ったら、出ている分も消し、この回は記録しない
                        self?.secureSeen = true
                        self?.stopLiveText()
                    }
                    self?.hud.typeWords()
                    ticks += 1
                    if ticks % 15 == 0 { self?.hud.follow() } // 話しながら別の画面へ移ったら、ついていく
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            ticker = timer
        case .transcribing: hud.show(.working)
        }
    }

    /// Enter（Return とテンキー）は録音を終えるため、Esc は取り消すため。どちらも修飾なし。登録した間は、前のアプリに届かない。
    /// Enter は録音している間、Esc は準備中から文字起こしが済むまで。押したままなら、離すまで取っておく。
    /// 登録できなければ、話すキーで終える。
    private func updateStopKeys() {
        let keys: [(id: HotKeyID, codes: [Int], wanted: Bool)] = [
            (.enter, [kVK_Return, kVK_ANSI_KeypadEnter], state == .recording),
            (.escape, [kVK_Escape], state != .idle),
        ]
        for key in keys {
            if !key.wanted, heldKeys[key.id] == nil {
                stopKeys.removeValue(forKey: key.id)?.forEach { UnregisterEventHotKey($0) }
            } else if stopKeys[key.id] == nil {
                let refs = key.codes.compactMap { registerHotKey(code: $0, modifiers: 0, id: key.id).ref }
                if !refs.isEmpty { stopKeys[key.id] = refs }
            }
        }
    }

    /// 押したままのキーが前のアプリに届くと、書きかけが送信されたり閉じたりするので、離すまで取っておく。
    private func hold(_ id: HotKeyID) {
        heldKeys[id]?.cancel() // 前の回の後始末が、この回のキーを手放さないように
        heldKeys[id] = Task {
            guard (try? await Task.sleep(for: .seconds(10))) != nil else { return }
            keyReleased(id) // 離したことが届かなくても、取ったままにしない
        }
    }

    func keyReleased(_ id: HotKeyID) {
        heldKeys.removeValue(forKey: id)?.cancel()
        updateStopKeys()
    }

    /// Enter が押された。録音中でなければ（終わった直後の連打など）何もしない。
    func enterPressed() {
        guard state == .recording else { return }
        hold(.enter)
        finishRecording()
    }

    func escapePressed() {
        guard state != .idle else { return }
        hold(.escape)
        cancelRecording()
    }

    /// 何もコピーせず・貼らず・記録せず、待機に戻る。番号を進めるので、この回の Task は何にも触らなくなる。
    private func cancelRecording() {
        turn += 1
        live?.stop()
        live = nil
        transcription?.cancel()
        transcription = nil
        let current = Opened(recorder: recorder), pending = opening
        recorder = nil
        opening = nil
        engine?.stop()
        engine = nil
        retrying = false
        booking.clear()
        updateFailed(.cancelled) // やり直しを取り消しても、期限内なら録音は残す
        setState(.idle)
        hud.show(.message("取り消しました", symbol: "xmark"), seconds: 1.5)
        Task {
            await Task.detached {
                current.recorder?.stop()
                current.recorder?.deleteRecording()
            }.value
            await pending?.value?.stop()
        }
    }

    /// マイクに声が入っているかを、波の動きで見せる。
    private func showLevel() {
        guard let recorder else { return }
        recorder.updateMeters()
        let power = recorder.averagePower(forChannel: 0), elapsed = GetCurrentEventTime() - startedAt
        hud.set(silent: silence.update(power: power, elapsed: elapsed))
        hud.set(left: secondsLeft(elapsed: elapsed, limit: maxSeconds))
        let level = Double(power + 50) / 38 // -50〜-12 dB を 0〜1 に
        hud.set(level: min(max(level, 0), 1))
    }

    /// 途中の文字を札に流す。パスワードの入力中は出さない。
    private func startLiveText(_ url: URL) {
        guard settings.bool(forKey: "liveText"), !IsSecureEventInputEnabled() else { return }
        let fixer = fixer, began = startedAt
        var first = true
        live = LiveText(url) { [weak self] text in
            guard let self, state == .recording, recorder?.url == url, live != nil else { return }
            if first { timing.info("途中の文字が出るまで \(GetCurrentEventTime() - began, format: .fixed(precision: 2)) 秒") }
            first = false
            liveWords = fixer.apply(to: text)
            hud.set(words: liveWords)
        }
    }

    /// 録音は続けたまま、途中の文字だけをやめて消す。
    private func stopLiveText() {
        guard let live else { return }
        live.stop()
        self.live = nil
        hud.clearWords()
    }

    private func play(_ sound: String) {
        if sound != "Tink", booking.silencesResult { return } // Tink は、録音が始まった合図
        if settings.bool(forKey: "sound") { NSSound(named: sound)?.play() }
    }

    /// 音と画面の表示で知らせる。
    private func signal(_ message: String, detail: String = "", sound: String) {
        lastNotice = message
        play(sound)
        let symbol = sound == "Basso" ? "exclamationmark.triangle.fill" : "doc.on.clipboard"
        hud.show(.message(message, detail: detail, symbol: symbol), seconds: 4)
    }

    /// time はキーが押された・離された時刻。長押しかどうかは、録音が始まってからの長さで決める
    /// （マイクが開くまでの遅れを数えると、離したとたんに空の録音で終わってしまう）。
    func hotKey(pressed: Bool, time: EventTime) {
        switch (state, pressed) {
        case (.idle, true) where !booking.ignores(at: time): startRecording()
        case (.recording, true): finishRecording()
        case (.recording, false) where !released && time - startedAt >= holdSeconds: finishRecording()
        case (.starting, false) where abandons(releasedAt: time, startedAt: nil),
             (.recording, false) where abandons(releasedAt: time, startedAt: startedAt):
            cancelRecording() // 予約を長押ししたまま、話さずに離した
        case (.starting, false), (.recording, false):
            released = true
            bookedAt = nil
        case (.transcribing, _):
            if pressed { booking.press(at: time) } else { booking.release(at: time, hold: holdSeconds) }
            hud.set(note: booking.isBooked ? "このあと録音します" : "")
        default: break // 短押しの離しと、準備中の操作は無視
        }
    }

    private func abandons(releasedAt: Double, startedAt: Double?) -> Bool {
        guard let bookedAt else { return false }
        return abandonsHeld(pressedAt: bookedAt, startedAt: startedAt, releasedAt: releasedAt, hold: holdSeconds)
    }

    /// 前の回の結果を届けたあとで、予約の録音を始める。出した知らせは札に添えて残す。
    private func startBooked() {
        let held = booking.heldSince
        guard let keyReleased = booking.take() else { return }
        let notice = lastNotice
        startRecording(keyReleased: keyReleased)
        bookedAt = held
        if state == .starting, let notice { hud.set(note: "前の回: " + notice) }
    }

    private func startRecording(keyReleased: Bool = false) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined: // 初回は許可を聞くだけ。許可のあと、もう一度押す
            Task {
                if await AVCaptureDevice.requestAccess(for: .audio) {
                    hud.show(.message("マイクを使えます。もう一度 \(keyName) を押して話してください"), seconds: 8)
                } else {
                    signalNoMicrophone()
                }
            }
            return
        default:
            signalNoMicrophone()
            return
        }
        released = keyReleased
        silence = SilenceWatch()
        bookedAt = nil
        turn += 1
        let number = turn // 取り消されたら番号が変わる
        lastRecord = nil
        secureSeen = IsSecureEventInputEnabled()
        liveWords = ""
        setState(.starting) // マイクが開くのを待たずに、押したことをすぐ見せる
        let saved = savedWords()
        fixer = saved.fixer
        words = saved.words
        opening = Task { // 話している間にモデルを読み込ませる
            let new = await Task.detached { Engine(words: saved.words) }.value
            if turn == number { engine = new }
            return new // 取り消した回の分は、取り消した側が止める
        }
        let folder = folder
        Task {
            let pressed = GetCurrentEventTime()
            let new = await Task.detached { Opened(recorder: openMicrophone(in: folder)) }.value.recorder
            let opened = GetCurrentEventTime()
            guard turn == number else { // マイクが開く前に取り消した
                let closing = Opened(recorder: new)
                await Task.detached {
                    closing.recorder?.stop()
                    closing.recorder?.deleteRecording()
                }.value
                return
            }
            startedAt = opened
            timing.info("マイクが開くまで \(opened - pressed, format: .fixed(precision: 2)) 秒")
            guard let new else {
                await opening?.value?.stop()
                guard turn == number else { return }
                opening = nil
                engine = nil
                setState(.idle)
                signal("録音できません", sound: "Basso")
                return
            }
            new.delegate = self
            recorder = new
            setState(.recording)
            startLiveText(new.url)
            let pending = opening
            opening = Task {
                let engine = await pending?.value
                guard !Task.isCancelled, turn == number else { return engine }
                engine?.follow(new.url)
                return engine
            }
            play("Tink") // マイクが開いてから鳴らす。声にかぶっても乱れないよう、いちばん短い音にする
        }
    }

    private func signalNoMicrophone() {
        signal("マイクの許可がありません", detail: "システム設定 → プライバシーとセキュリティ → マイク で Setsuna をオン",
               sound: "Basso")
    }

    /// 上限時間に達した（または録音が中断された）とき
    nonisolated func audioRecorderDidFinishRecording(_ finished: AVAudioRecorder, successfully flag: Bool) {
        let url = finished.url
        Task { @MainActor in
            if self.state == .recording, self.recorder?.url == url { self.finishRecording(byKey: false) }
        }
    }

    /// byKey が false（上限や中断で終わった）なら貼らない。止め忘れた録音が、そのとき前にあるアプリへ入らないように。
    private func finishRecording(byKey: Bool = true) {
        guard let current = recorder else { return }
        booking.recordingEnded(at: GetCurrentEventTime(), byKey: byKey)
        recorder = nil
        live?.stop() // 本番の文字起こしの邪魔をしないよう、先に止める
        live = nil
        let url = current.url
        setState(.transcribing)
        let target = byKey ? NSWorkspace.shared.frontmostApplication : nil
        if IsSecureEventInputEnabled() { secureSeen = true }
        // 取り消して次の回が始まると変わるので、この回の分はここで持つ
        let number = turn, pending = opening, words = words, fixer = fixer
        Task {
            var kept = false // 残す回は、ここで録音を消さない（remember か updateFailed が消す）
            defer { if !kept { try? FileManager.default.removeItem(at: url) } }
            let ended = GetCurrentEventTime(), length = ended - startedAt
            let closing = Opened(recorder: current)
            await Task.detached { closing.recorder?.stop() }.value // ここでマイクが閉じる
            let closed = GetCurrentEventTime() - ended
            let engine = await pending?.value
            guard turn == number else { return }
            opening = nil
            let ready = GetCurrentEventTime() - ended
            let dropFillers = settings.bool(forKey: "dropFillers")
            let work = Task { await transcribe(url, engine: engine, words: words, fixer: fixer, dropFillers: dropFillers) }
            transcription = work
            let outcome = await work.value
            guard turn == number else { return }
            transcription = nil
            self.engine = nil
            timing.notice("話した長さ \(length, format: .fixed(precision: 1)) 秒、マイクを閉じるまで \(closed, format: .fixed(precision: 2)) 秒、エンジンの用意まで \(ready, format: .fixed(precision: 2)) 秒、文字になるまで \(GetCurrentEventTime() - ended, format: .fixed(precision: 2)) 秒")
            lastNotice = nil
            setState(.idle)
            defer { startBooked() } // 結果を届けてから
            switch outcome {
            case .text(let text, let raw, let source, let partial):
                updateFailed(.newText)
                let output = shouldStyleForChat(mode: chatStyleMode, bundleID: target?.bundleIdentifier) ? styleForChat(text) : text
                lastText = output
                let fallback = source != "builtin" ? ""
                    : verifiedContents() == nil ? "アプリの中身が変わっています。入れ直してください"
                    : "予備の Mac 標準の認識を使いました"
                let copied = deliver(output, partial: partial, detail: fallback, to: target)
                if copied, byKey, settings.bool(forKey: "history"), !secureSeen, !IsSecureEventInputEnabled() {
                    let entry = History.Entry(date: Date(), seconds: (length * 10).rounded() / 10, engine: source,
                                              partial: partial, raw: raw, text: output, live: liveWords)
                    kept = true
                    remember(entry, audio: url)
                }
            case .silent:
                updateFailed(.newSilent)
                signal("声が聞こえませんでした", detail: "短すぎるか、マイクに音が入っていません", sound: "Basso")
            case .failed:
                kept = !secureSeen && !IsSecureEventInputEnabled()
                updateFailed(.newFailure(kept ? url : nil))
                signal("文字にできませんでした", detail: kept ? "メニューからやり直せます（10分間）" : "", sound: "Basso")
            }
        }
    }

    // MARK: 失敗した回のやり直し

    /// 起きたことを伝えて、要らなくなった録音を消す。
    private func updateFailed(_ event: FailedKeep.Event) {
        if let url = failed.handle(event, retrying: retrying) { try? FileManager.default.removeItem(at: url) }
        if failed.url == nil {
            failedTimer?.invalidate()
            failedTimer = nil
        } else if failedTimer == nil {
            // 残り時間ではなく時刻で確かめる（スリープ中はタイマーが進まないため）
            let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.expireFailed() }
            }
            RunLoop.main.add(timer, forMode: .common)
            failedTimer = timer
        }
    }

    func expireFailed() { updateFailed(.tick) }

    /// 結果はコピーだけ。どこで使うかは分からないので貼らない。失敗したら、期限を延ばさず残す。
    @objc private func retryFailed() {
        expireFailed()
        guard state == .idle, let url = failed.url else { return }
        hud.clearWords()
        turn += 1
        let number = turn
        lastRecord = nil
        retrying = true
        setState(.transcribing)
        let saved = savedWords(), dropFillers = settings.bool(forKey: "dropFillers")
        let pending = Task { await Task.detached { Engine(words: saved.words) }.value }
        opening = pending
        Task {
            let new = await pending.value
            guard turn == number else { return }
            opening = nil
            engine = new
            let work = Task {
                await transcribe(url, engine: new, words: saved.words, fixer: saved.fixer, dropFillers: dropFillers)
            }
            transcription = work
            let outcome = await work.value
            guard turn == number else { return }
            transcription = nil
            engine = nil
            retrying = false
            lastNotice = nil
            setState(.idle)
            defer { startBooked() }
            switch outcome {
            case .text(let text, _, _, let partial):
                updateFailed(.retryText)
                lastText = text
                if copy(text) { signal("⌘V で貼れます" + (partial ? "（聞き取れない所あり）" : ""), sound: "Glass") }
            case .silent:
                updateFailed(.retrySilent)
                signal("声が聞こえませんでした", sound: "Basso")
            case .failed:
                updateFailed(.retryFailed)
                signal("文字にできませんでした", sound: "Basso")
            }
        }
    }

    /// コピーして、できればカーソルの所へ貼る。target は話し終えたときに前面にいたアプリ。
    /// 文字にしている間に別のアプリへ移っていたら、違う所に入らないよう貼らない。
    /// パスワードの入力中と、話している間に一度でもパスワードの入力中だった回も貼らない（同じアプリのふつうの欄へ移っていることがある）。
    /// 仕上がった文は画面に出さない（メニューから見直せる）。画面に出るのは、話している間の途中の文字だけ。
    private func deliver(_ text: String, partial: Bool, detail: String, to target: NSRunningApplication?) -> Bool {
        let note = partial ? "（聞き取れない所あり）" : ""
        func pastable() -> Bool {
            settings.bool(forKey: "autoPaste") && target != nil && NSWorkspace.shared.frontmostApplication == target
                && !secureSeen && !IsSecureEventInputEnabled() && canPaste(into: target?.bundleIdentifier)
        }
        // 自動で貼れるときだけ控える。読むと確認の窓が出る状態では読まない（窓が出て貼り付けが止まる）
        let before = settings.bool(forKey: "restoreClipboard") && canReadClipboard && pastable() ? clipboard.take() : nil
        guard copy(text) else {
            if let before { clipboard.writeBack(before) } // コピーの前に消えた分を戻す
            return false
        }
        let count = NSPasteboard.general.changeCount // 貼る前の値を目印にする
        if pastable(), paste() {
            if let before { clipboard.restore(before, count: count) }
            let number = turn, mode = autoSendMode
            if let target, shouldAutoSend(mode: mode, bundleID: target.bundleIdentifier, partial: partial) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    MainActor.assumeIsolated {
                        // 待っている間に別の録音やコピーが始まったら送らない。
                        guard let self, self.turn == number, self.autoSendMode == mode,
                              NSPasteboard.general.changeCount == count, pastable() else { return }
                        self.sendReturn(command: mode == .aiCommandEnter)
                    }
                }
            }
            if note.isEmpty, detail.isEmpty { // うまくいったときは印だけ
                play("Glass")
                hud.show(.done, seconds: 0.9)
            } else {
                signal("貼りました" + note, detail: detail, sound: "Glass")
            }
        } else {
            signal("⌘V で貼れます" + note, detail: detail, sound: "Glass")
        }
        return true
    }

    /// 声と文を裏で残してから、録音の一時ファイルを消す。失敗しても、貼り付けには響かない。
    private func remember(_ entry: History.Entry, audio: URL) {
        let history = history, number = turn, generation = historyGeneration
        historyQueue.async {
            defer { try? FileManager.default.removeItem(at: audio) }
            do {
                let name = try history.save(entry, audio: audio)
                Task { @MainActor in
                    if self.turn == number, self.historyGeneration == generation { self.lastRecord = (name, false) }
                }
            } catch {
                timing.error("記録を残せませんでした")
            }
        }
    }

    /// この Mac の中だけにコピーする（Handoff で、ほかの Apple 機器へ渡さない）。
    private func copy(_ text: String) -> Bool {
        clipboard.drop()
        NSPasteboard.general.prepareForNewContents(with: .currentHostOnly)
        if NSPasteboard.general.setString(text, forType: .string) { return true }
        signal("コピーできませんでした", sound: "Basso")
        return false
    }

    /// 確認の窓を出さずに、ほかのアプリがコピーした物を読めるか。
    private var canReadClipboard: Bool { NSPasteboard.general.accessBehavior == .alwaysAllow }

    /// 1回読んで、確認の窓を出させる。読んだ中身は使わずに捨てる。
    private func requestClipboard() {
        _ = NSPasteboard.general.string(forType: .string)
        if canReadClipboard { return }
        hud.show(.message("Setsuna の貼り付けを「許可」にしてください",
                          detail: "システム設定 → プライバシーとセキュリティ → ほかのAppからペースト"), seconds: 20)
    }

    /// ⌘V を1回押す。
    private func paste() -> Bool {
        let keys = [true, false].compactMap {
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: $0)
        }
        guard keys.count == 2 else { return false }
        for key in keys {
            key.flags = .maskCommand
            key.post(tap: .cgSessionEventTap)
        }
        return true
    }

    /// Return（または ⌘+Return）を1回押す。
    private func sendReturn(command: Bool) {
        let keys = [true, false].compactMap {
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: $0)
        }
        guard keys.count == 2 else { return }
        for key in keys {
            key.flags = command ? .maskCommand : []
            key.post(tap: .cghidEventTap)
        }
    }

    /// ⌘V を送る許可があるか。macOS 27.3 からは、アプリごとにも許可できる。
    /// into を省くと、どれか1つのアプリにでも許可があれば true。
    private func canPaste(into bundle: String? = nil) -> Bool {
        if CGPreflightPostEventAccess() { return true }
        // この名前は 27.3 から。古い SDK で組み立てても同じ動きになるように、動かす Mac の中を名前で探す。
        let anyImage = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        if let bundle, let symbol = dlsym(anyImage, "kAXTrustedCheckOptionTargetBundleIdentifier") {
            let key = symbol.load(as: Unmanaged<CFString>.self).takeUnretainedValue() as String
            return AXIsProcessTrustedWithOptions([key: bundle] as CFDictionary)
        }
        return AXIsProcessTrusted()
    }

    /// 許可を求める。27.3 では窓が出ずに「最近の要求」へ載るだけなので、設定の画面も開いて手順を見せる。
    private func requestPaste() {
        _ = CGRequestPostEventAccess()
        let pane = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
        hud.show(.message("Setsuna を許可してください", detail: "一覧でオンにする。無ければ ＋ →「最近の要求」→ Setsuna"), seconds: 20)
    }

    // MARK: メニューと設定

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, on: Bool = false, to menu: NSMenu) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
            return item
        }
        _ = add("\(keyName) を長押し＝離すと終了／短押し＝もう一度で終了（Enter でも終了）", nil, to: menu)
        // 起動してからまだ結果が無いときに押せると、何も起きず、前にコピーした物が貼られてしまう
        _ = add("直近の結果をもう一度コピー" + (lastText == nil ? "（まだありません）" : ""),
                lastText == nil ? nil : #selector(copyAgain), to: menu)
        _ = add("直前の文を直して覚える…", lastText != nil && state == .idle && !learning ? #selector(learn) : nil, to: menu)
        expireFailed()
        _ = add("失敗した録音をもう一度文字にする", failed.url != nil && state == .idle ? #selector(retryFailed) : nil, to: menu)
        menu.addItem(.separator())
        func addSwitch(_ title: String, _ key: String, on: Bool) {
            add(title, #selector(toggleSetting), on: on, to: menu).representedObject = key
        }
        let autoPaste = settings.bool(forKey: "autoPaste")
        addSwitch(autoPaste && !canPaste() ? "自動で貼る（許可を出す…）" : "自動で貼る", "autoPaste", on: autoPaste && canPaste())
        let restore = settings.bool(forKey: "restoreClipboard")
        addSwitch(restore && !canReadClipboard ? "コピーしてあった物を戻す（許可を出す…）" : "コピーしてあった物を戻す",
                  "restoreClipboard", on: restore && canReadClipboard)
        addSwitch("音で知らせる", "sound", on: settings.bool(forKey: "sound"))
        addSwitch("話しながら文字を出す", "liveText", on: settings.bool(forKey: "liveText"))
        addSwitch("「えっと」などを消す", "dropFillers", on: settings.bool(forKey: "dropFillers"))
        let chatModes = NSMenu()
        for mode in ChatStyleMode.allCases {
            add(mode.label, #selector(chooseChatStyleMode), on: mode == chatStyleMode, to: chatModes).representedObject = mode.rawValue
        }
        add("句点を「！」「？」にする", nil, to: menu).submenu = chatModes
        let autoSendModes = NSMenu()
        for mode in AutoSendMode.allCases {
            add(mode.label, #selector(chooseAutoSendMode), on: mode == autoSendMode, to: autoSendModes).representedObject = mode.rawValue
        }
        add("自動で送信する", nil, to: menu).submenu = autoSendModes
        let keys = NSMenu()
        for (index, key) in talkKeys.enumerated() {
            add(key.name, #selector(chooseKey), on: index == talkKey, to: keys).tag = index
        }
        add("話すキー", nil, to: menu).submenu = keys
        let models = NSMenu(), current = modelName, names = modelNames(in: modelsPath)
        var mark = ""
        for name in names {
            // 既定の物だけなら、選ぶ余地が無いので調べない（入れるときに setup-mac.sh が確かめている）
            let checked = names == [defaultModel] ? true : modelCheck(name).known
            let note = checked == true ? "" : checked == false ? "（確かめていないモデル）" : "（確認中）"
            add(name + note, #selector(chooseSpeechModel), on: name == current, to: models).representedObject = name
            if name == current, checked == false { mark = "（確かめていないモデル）" }
        }
        if models.items.isEmpty { _ = add("モデルがありません", nil, to: models) }
        add("音声モデル" + mark, nil, to: menu).submenu = models
        _ = add("よく使う単語を編集…", #selector(editWords), to: menu)
        let ignored = parseWords(wordsText()).ignored
        if ignored > 0 { _ = add("⚠️ 単語だけの行は\(maxWords)個まで（下の\(ignored)個は使っていません）", #selector(editWords), to: menu) }
        menu.addItem(.separator())
        addSwitch("話した内容を残す（この Mac の中だけ）", "history", on: settings.bool(forKey: "history"))
        // 押せないときは action を渡さない（灰色になる）
        let exists = FileManager.default.fileExists(atPath: history.folder.path)
        _ = add("今のは間違い（印を付ける）", lastRecord == nil ? nil : #selector(markWrong),
                on: lastRecord?.wrong == true, to: menu)
        _ = add("記録のフォルダを開く", exists ? #selector(openHistory) : nil, to: menu)
        _ = add("記録を全部消す…", exists ? #selector(clearHistory) : nil, to: menu)
        menu.addItem(.separator())
        menu.addItem(withTitle: "終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    /// オンオフの項目。representedObject が設定の名前。
    @objc private func toggleSetting(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        if key == "autoPaste", !canPaste() { // 許可が無ければ、オンのまま（またはオンにして）許可を求める
            settings.set(true, forKey: key)
            requestPaste()
            return
        }
        if key == "restoreClipboard", !canReadClipboard {
            settings.set(true, forKey: key)
            requestClipboard()
            return
        }
        let on = !settings.bool(forKey: key)
        if key == "history", on, !confirm("話した内容をこの Mac に残しますか？", button: "残す", detail: """
            声と文が30日残ります（この Mac の中だけで、どこへも送りません）。
            記録を AI に見せると、その AI の会社へ送られます。
            メニューの「記録を全部消す…」で、いつでも消せます。
            """) { return }
        settings.set(on, forKey: key)
        if key == "liveText", !on { stopLiveText() }
    }

    @objc private func chooseChatStyleMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, ChatStyleMode(rawValue: raw) != nil else { return }
        settings.set(raw, forKey: "chatStyleMode")
    }

    @objc private func chooseAutoSendMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, AutoSendMode(rawValue: raw) != nil else { return }
        settings.set(raw, forKey: "autoSendMode")
    }

    @objc private func chooseKey(_ sender: NSMenuItem) {
        guard state == .idle, sender.tag != talkKey else { return }
        if useKey(sender.tag) {
            settings.set(sender.tag, forKey: "talkKey")
            hud.show(.message("\(keyName) で話せます"), seconds: 3)
        } else {
            _ = useKey(talkKey) // 元のキーに戻す
            signalKeyTaken(talkKeys[sender.tag].name)
        }
    }

    /// そのモデルが表と同じ中身か。known は、まだ調べ終えていなければ nil。
    /// 名前が表に無ければ読まずに分かる。あれば、裏でハッシュを計算する（大きさか更新日時が変わるまで1回だけ）。
    private func modelCheck(_ name: String) -> (known: Bool?, task: Task<Void, Never>) {
        guard checkedModels[name] != nil else { return (false, Task {}) }
        let path = modelsPath + "/" + name, file = fileStamp(path)
        if let task = modelChecks[file] { return (checkedFiles[file], task) }
        let hashing = Task.detached(priority: .utility) { sha256(ofFile: path) }
        let task = Task {
            // 読めなかったときと、読んでいる間に差し替わったときは、結果を残さない（次に見たときに調べ直す）
            if let sha = await hashing.value, fileStamp(path) == file {
                checkedFiles[file] = isCheckedModel(name: name, sha256: sha)
            } else {
                modelChecks[file] = nil
            }
        }
        modelChecks[file] = task
        return (nil, task)
    }

    @objc private func chooseSpeechModel(_ sender: NSMenuItem) {
        guard state == .idle, let name = sender.representedObject as? String else { return }
        modelChoice += 1
        let choice = modelChoice
        if name == modelName { return }
        let check = modelCheck(name)
        if let known = check.known { return useModel(name, checked: known, choice: choice) }
        hud.show(.message("モデルを確かめています", detail: "終わったら切り替えます", symbol: "hourglass"), seconds: 3)
        Task {
            await check.task.value
            guard await idleToSwitch(choice) else { return }
            // 確認の窓を Task の中から開くと、閉じるまでほかの Task（マイクを閉じる処理など）が止まるので、外で開く。
            // メニューを開いている間は呼ばれずに待つので、その間に選び直していないかを見る。
            // 結果も取り直す（調べたあとに差し替わっていれば、確かめていない物として聞く）
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    guard choice == self.modelChoice, self.state == .idle else { return }
                    guard let known = self.modelCheck(name).known else {
                        self.signal("モデルを確かめられません", detail: name, sound: "Basso")
                        return
                    }
                    self.useModel(name, checked: known, choice: choice)
                }
            }
        }
    }

    /// 話している途中なら、終わるまで待つ。待つ間に別のモデルを選んだら false。
    private func idleToSwitch(_ choice: Int) async -> Bool {
        while state != .idle, choice == modelChoice { try? await Task.sleep(for: .milliseconds(300)) }
        return choice == modelChoice
    }

    /// 待機中に切り替える。確かめていないモデルは、本人に聞いてから。Task の中から呼ばない（窓を開くため）。
    private func useModel(_ name: String, checked: Bool, choice: Int) {
        guard state == .idle else { return }
        if !checked, !confirm("確かめていないモデルです", button: "使う", detail: """
            \(name) は、中身を確かめた表にありません。
            出どころが分かるファイルだけを使ってください。文字にできないことや、結果がおかしいことがあります。
            """) { return }
        Task { // 窓を開いている間に、録音が始まったりファイルが消えたりしうる
            guard await idleToSwitch(choice) else { return }
            guard isRegularFile(modelsPath + "/" + name) else {
                return signal("モデルが見つかりません", detail: name, sound: "Basso")
            }
            settings.set(name, forKey: "model")
            warmUpEngine(ready: hotKeyRef != nil)
        }
    }

    private func useKey(_ index: Int) -> Bool {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        let (status, ref) = registerHotKey(code: talkKeys[index].code, modifiers: talkKeys[index].modifiers, id: .talk)
        hotKeyRef = ref
        return status == noErr
    }

    private func signalKeyTaken(_ name: String) {
        signal("\(name) を使えません", detail: "ほかのアプリが同じキーを使っています", sound: "Basso")
    }

    /// 単語の一覧を、いつものテキストエディタで開く。無ければ最初の単語を入れて作る。
    @objc private func editWords() {
        let url = URL(fileURLWithPath: supportPath + "/words.txt")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? initialWords.write(to: url, atomically: true, encoding: .utf8)
        }
        if !NSWorkspace.shared.open(url) { signal("単語の一覧を開けません", sound: "Basso") }
    }

    // MARK: 覚えさせる

    /// 常駐アプリはメニューバーが無いので、窓の中で ⌘C・⌘V などが効くように、見えない編集メニューを置く。
    private func installEditMenu() {
        let edit = NSMenu(title: "編集")
        edit.addItem(withTitle: "取り消す", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "やり直す", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(withTitle: "カット", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "コピー", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "ペースト", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "すべてを選択", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let main = NSMenu()
        main.addItem(withTitle: "編集", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = main
    }

    /// 直前の文を直してもらい、違った所を選んで words.txt に足す。
    @objc private func learn() {
        guard let original = lastText, state == .idle, !learning else { return }
        learning = true
        defer { learning = false }
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 380, height: 110)
        scroll.borderType = .bezelBorder
        guard let text = scroll.documentView as? NSTextView else { return }
        text.string = original
        text.font = .systemFont(ofSize: 13)
        text.isRichText = false
        text.allowsUndo = true
        text.isAutomaticQuoteSubstitutionEnabled = false // 勝手に書き換わると、違いに数えてしまう
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        guard ask("直前の文を直してください", button: "次へ", view: scroll, focus: text) else { return }

        let found = candidates(from: original, to: text.string)
        if found.isEmpty {
            hud.show(.message("覚える所がありません", detail: "足しただけ・消しただけ・長い直しは覚えません", symbol: "checkmark"), seconds: 4)
            return
        }
        let fixes = parseWords(wordsText()).fixes
        let boxes = found.map { pair in
            let all = heards(of: pair, in: fixes).joined(separator: "、") // 一緒に向け直す聞こえ方も見せる
            let box = NSButton(checkboxWithTitle: "\(all) → \(pair.written)" + (pair.weak ? "（別の文も変わるかも）" : ""),
                               target: nil, action: nil)
            box.state = pair.weak ? .off : .on
            return box
        }
        let stack = NSStackView(views: boxes)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame.size = stack.fittingSize
        var list: NSView = stack
        if stack.frame.height > 300 { // 多いときは、送って見る
            let long = NSScrollView(frame: NSRect(x: 0, y: 0, width: max(380, stack.frame.width + 20), height: 300))
            long.documentView = stack
            long.hasVerticalScroller = true
            long.drawsBackground = false
            stack.scroll(NSPoint(x: 0, y: stack.frame.height))
            list = long
        }
        guard ask("次の直し方を覚えますか？", detail: "これから話す、どの文でも置き換えます", button: "覚える", view: list)
        else { return }
        let chosen = zip(found, boxes).filter { $0.1.state == .on }.map(\.0)
        if chosen.isEmpty { return }
        if addFixes(chosen, toFile: supportPath + "/words.txt") {
            hud.show(.message("覚えました", detail: "次に話すときから使います", symbol: "checkmark"), seconds: 3)
        } else {
            signal("覚えられませんでした", detail: "単語の一覧を読み書きできません", sound: "Basso")
        }
    }

    private func ask(_ title: String, detail: String = "", button: String, view: NSView, focus: NSView? = nil) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.accessoryView = view
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "やめる") // Esc は割り当てない（変換の取り消しで窓ごと閉じないように）
        alert.layout()
        alert.window.initialFirstResponder = focus
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// はい・やめるを聞く。
    private func confirm(_ title: String, button: String, detail: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "やめる")
        NSApp.activate() // 常駐アプリは後ろにいるので、前に出す
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc private func markWrong() {
        guard let name = lastRecord?.name else { return }
        let history = history
        if historyQueue.sync(execute: { history.markWrong(name) }) {
            lastRecord = (name, true)
            hud.show(.message("間違いの印を付けました", symbol: "checkmark"), seconds: 2)
        } else {
            signal("印を付けられませんでした", sound: "Basso")
        }
    }

    @objc private func openHistory() {
        if !NSWorkspace.shared.open(history.folder) { signal("記録のフォルダを開けません", sound: "Basso") }
    }

    @objc private func clearHistory() {
        guard confirm("記録を全部消しますか？", button: "全部消す", detail: "残してある声と文を消します。元に戻せません。")
        else { return }
        historyGeneration += 1
        let history = history
        historyQueue.sync { history.clear() }
        lastRecord = nil
    }

    @objc private func copyAgain() {
        guard let lastText, copy(lastText) else { return }
        signal("⌘V で貼れます", detail: lastText.replacingOccurrences(of: "\n", with: " "), sound: "Glass")
    }
}

// MARK: - ホットキー

/// 登録するキーの番号。届いたときに、どれが押されたかを見分ける。
enum HotKeyID: UInt32 { case talk = 1, enter = 2, escape = 3 }

/// 話すキーは押す・離すの両方を App に渡す。Enter と Esc は、押したことと、離して手放せることを渡す。
@MainActor
func installHotKeyHandler() -> OSStatus {
    var types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
        EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
    }
    return InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
        var key = EventHotKeyID()
        guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr else { return noErr }
        let id = HotKeyID(rawValue: key.id)
        let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
        let time = GetEventTime(event)
        MainActor.assumeIsolated {
            let app = NSApp.delegate as? App
            switch id {
            case .talk: app?.hotKey(pressed: pressed, time: time)
            case .enter: if pressed { app?.enterPressed() } else { app?.keyReleased(.enter) }
            case .escape: if pressed { app?.escapePressed() } else { app?.keyReleased(.escape) }
            case nil: break
            }
        }
        return noErr
    }, types.count, &types, nil, nil)
}

@MainActor
func registerHotKey(code: Int, modifiers: Int, id: HotKeyID) -> (status: OSStatus, ref: EventHotKeyRef?) {
    var ref: EventHotKeyRef?
    let key = EventHotKeyID(signature: OSType(0x564B_4559), id: id.rawValue) // "VKEY"
    let status = RegisterEventHotKey(UInt32(code), UInt32(modifiers), key, GetApplicationEventTarget(), 0, &ref)
    return (status, ref)
}

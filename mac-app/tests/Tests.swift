import AppKit
import AVFoundation

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func check<T: Equatable>(_ actual: T, _ expected: T, line: Int = #line) {
    checks += 1
    if actual == expected { return }
    failures += 1
    print("失敗（\(line)行目）: \(actual) ≠ \(expected)")
}

func testParseWords() {
    let parsed = parseWords("# 見出し\n\n GitHub \nコーデックス、コーテックス = Codex\nクロード コード＝Claude Code\n= 空\nオルカ =\n")
    check(parsed.words, ["GitHub"])
    check(parsed.fixes, ["コーデックス": "Codex", "コーテックス": "Codex", "クロードコード": "Claude Code"])
    check(parseWords("").words, defaultWords)
    let many = (1...12).map { "語\($0)" }
    func ignored(_ n: Int) -> Int { parseWords(many.prefix(n).joined(separator: "\n")).ignored }
    check(parseWords(many.joined(separator: "\n")).words, Array(many.prefix(maxWords)))
    check([0, 9, 10, 11, 12].map(ignored), [0, 0, 0, 1, 2])
    check(parseWords("Codex\nCodex\nNotion").words, ["Codex", "Notion"]) // 同じ単語は1つに数える
    check(parseWords((many + ["ネクスト = Next.js"]).joined(separator: "\n")).fixes, ["ネクスト": "Next.js"]) // 直し方の行は、上限の後ろでも効く
    check(parseWords("コーデックス = Codex").words, defaultWords)
}

func testApplyFixes() {
    let fixer = Fixer(["コーデックス": "Codex", "クロードコード": "Claude Code", "オルカ": "Orca", "git": "Git",
                       "オルカの指揮": "Orca の指揮役"])
    check(fixer.apply(to: "コーデックスに聞く"), "Codexに聞く")
    check(fixer.apply(to: "クロード コードで直す"), "Claude Codeで直す")
    check(fixer.apply(to: "クロード  コードで直す"), "Claude Codeで直す") // 複数空白
    check(Fixer(["バーセル": "Vercel"]).apply(to: "ハ\u{3099}ーセル"), "Vercel") // NFD 入力も NFC で一致
    check(fixer.apply(to: "オルカを開く。オルカンを買う"), "Orcaを開く。オルカンを買う")
    check(fixer.apply(to: "GIT と digit"), "Gitとdigit")
    check(fixer.apply(to: "オルカの指揮とオルカ"), "Orca の指揮役とOrca")
    check(fixer.apply(to: "コーデックスとコーデックス"), "CodexとCodex") // 同じ道具を何度でも使える
    check(Fixer([:]).apply(to: "そのまま"), "そのまま")
    check(Fixer(["a": "b", "b": "c"]).apply(to: "a b"), "b c") // 直した結果は、もう一度直さない
    // 英数字をつなぐ「. - _」の隣には当てない
    let joined = Fixer(["next": "Nuxt"])
    for text in ["Next.js", "next-auth", "next_page", "my.next", "my-next"] { check(joined.apply(to: text), text) }
    for (text, fixed) in [("next.", "Nuxt."), ("next. ok", "Nuxt. ok"), ("next.です", "Nuxt.です"), (".next", ".Nuxt"),
                          ("next - ok", "Nuxt - ok")] { check(joined.apply(to: text), fixed) }
    // 今ある形の行（カタカナの聞こえ方・点を含む語）は変わらない
    let dotted = Fixer(["コーデックス": "Codex", "next.js": "Next.js", ".env": ".env.local", "ドット": "."])
    check(dotted.apply(to: "コーデックス.mdとfoo-コーデックス"), "Codex.mdとfoo-Codex")
    check(dotted.apply(to: "NEXT.JSと.envと.envを"), "Next.jsと.env.localと.env.localを")
    check(dotted.apply(to: "aドットb"), "a.b")
    // 単語ごとに空白を入れて返してきた文は詰める。英数字どうしの間と、直した先に書いてある空白は残す
    check(fixer.apply(to: "昨日 お 願い した 件、 どこ まで 終わって る か 教えて。"), "昨日お願いした件、どこまで終わってるか教えて。")
    check(fixer.apply(to: "クロード コード と オルカ の 指揮 を 比べて。"), "Claude CodeとOrca の指揮役を比べて。")
    for (text, fixed) in [("Claude Code と Antigravity の どちら", "Claude CodeとAntigravityのどちら"), ("午後 3時", "午後3時"),
                          ("昨日　お願い", "昨日お願い"), ("Please check it. OK?", "Please check it. OK?"), ("12 000 円", "12 000円"),
                          ("データ ベース", "データベース"), ("", "")] { check(Fixer([:]).apply(to: text), fixed) }
    // 声の無い録音から作られる、1文字だけの文
    for text in ["は。", "は", "ア", " え？ "] { check(isLoneKana(text), true) }
    for text in ["はい。", "", "。", "木", "A", "OK"] { check(isLoneKana(text), false) }
    // 「はい」の一言が「Hi!」になる聞き違い
    for engine in ["Hi!", "Hai!", "Aye."] { check(isHiForHai(engine, builtin: "はい。"), true) }
    for (engine, builtin) in [("Hi!", "ハイ、元気"), ("Hi there!", "はい。"), ("Vercel", "はい"), ("Hi!", "")] {
        check(isHiForHai(engine, builtin: builtin), false)
    }
}

/// 1秒の小さな音の wav を作る。
func makeWave(_ url: URL) throws {
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
                                   AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
    let file = try AVAudioFile(forWriting: url, settings: settings)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16000)!
    buffer.frameLength = 16000
    for i in 0..<16000 { buffer.floatChannelData![0][i] = sin(Float(i) / 10) * 0.1 }
    try file.write(from: buffer)
    file.close()
}

func testFillers() {
    let cases: [(String, String)] = [
        // 消す
        ("えっと、この 資料を印刷して えっと 会議で配ります。", "この 資料を印刷して 会議で配ります。"),
        ("この資料をえっと、PDFにまとめて、えーと、配ります。", "この資料をPDFにまとめて、配ります。"),
        ("えーっと、あのー、明日の会議なんですけど。", "明日の会議なんですけど。"),
        ("あのーー次はえーっとー、テストです。", "次はテストです。"),
        ("えっとー次は、えーっと確認します。", "次は、確認します。"),
        ("んー、ちょっと待ってください。", "ちょっと待ってください。"),
        ("はい。んーと、どうしようかな。", "はい。どうしようかな。"),
        ("えー、本日はよろしくお願いします。", "本日はよろしくお願いします。"),
        ("ええと、次の議題はですね。", "次の議題はですね。"),
        ("あのう、すみません。あの人は誰ですか？", "すみません。あの人は誰ですか？"),
        ("あの、これなんですけど", "これなんですけど"),
        ("はい、えと、お願いします", "はい、お願いします"),
        ("それは、えっと。", "それは。"),
        ("それは えっと。", "それは。"),
        ("それは、えっと", "それは"),
        ("わかりました。えーと。次に進みます。", "わかりました。次に進みます。"),
        ("えっと、えっと、あのー なんだっけ？", "なんだっけ？"),
        ("それでえっと次の話です。", "それで次の話です。"),
        ("それで、えっと、驚くと思います。", "それで、驚くと思います。"),
        ("えっとお願いします", "お願いします"),
        ("えっとね、明日やります", "明日やります"),
        ("えっとですね、確認します", "確認します"),
        ("えっとですね、それは", "それは"),
        // 消さない
        ("へえっと感心した", "へえっと感心した"),
        ("ひえっと飛び上がる", "ひえっと飛び上がる"),
        ("げえっと声が出た", "げえっと声が出た"),
        ("すげえっと騒ぐ", "すげえっと騒ぐ"),
        ("おえーと吐いた", "おえーと吐いた"),
        ("おえっと吐いた", "おえっと吐いた"),
        ("あのーと声をかけた", "あのーと声をかけた"),
        ("あのーと言った", "あのーと言った"),
        ("えっと思ったんですけど", "えっと思ったんですけど"),
        ("えっと驚く話です", "えっと驚く話です"),
        ("えっと言う間もなく", "えっと言う間もなく"),
        ("えっという間でした", "えっという間でした"),
        ("えっとなりました", "えっとなりました"),
        ("えっとした顔", "えっとした顔"),
        ("ええと思う", "ええと思う"),
        ("えーと思うよ", "えーと思うよ"),
        ("あの人に聞きます", "あの人に聞きます"),
        ("あの、人に聞きます。その、あの件は", "人に聞きます。その、あの件は"),
        ("えーそうなの", "えーそうなの"),
        ("えー？本当？", "えー？本当？"),
        ("ねえ、あのね", "ねえ、あのね"),
        ("ねえー、聞いて", "ねえー、聞いて"),
        ("ええー、そうなの", "ええー、そうなの"),
        ("え、本当ですか", "え、本当ですか"),
        ("まあ、なんか、その、うーん、難しいですね。", "まあ、なんか、その、難しいですね。"),
        ("うーんー、どうかな", "どうかな"),
        ("GitHub  に ,  上げる。。", "GitHub  に ,  上げる。。"), // 言いよどみが無ければ、何も変えない
        ("何を食べましょう。うーん、迷いますね。", "何を食べましょう。迷いますね。"),
        ("う〜ん、うーんと、難しい", "難しい"),
        ("はい。うーーん。次です。", "はい。次です。"),
        ("それは、うーん", "それは"),
        ("行けますか？うーん、無理です。", "行けますか？無理です。"),
        ("うーん。", "うーん。"),
        ("うーんと唸った", "うーんと唸った"),
        ("うーん難しい", "うーん難しい"),
        ("うーんって感じ", "うーんって感じ"),
        ("うーんという声", "うーんという声"),
        ("うん、そうです", "うん、そうです"),
        ("ううん、違います", "ううん、違います"),
        ("「うーん」と言う", "「うーん」と言う"),
        ("「うーん。」と言う", "「うーん。」と言う"),
        ("うーんざりだ", "うーんざりだ"),
        ("それはうーん、どうだろう", "それはうーん、どうだろう"),
        ("えっと叫んだ", "えっと叫んだ"),
        ("みんながえっと叫んだ", "みんながえっと叫んだ"),
        ("えっとしか言えない", "えっとしか言えない"),
        ("えっとしかしですね", "しかしですね"),
        ("んーっと、どうしよう", "どうしよう"),
        ("んーっと今日は休み", "今日は休み"),
        ("んーん、違う", "んーん、違う"),
        ("んーっと思った", "んーっと思った"),
        ("えーとんでもない話", "えーとんでもない話"),
        ("えーとっても良い", "えーとっても良い"),
        ("えーとって来て", "えーとって来て"),
        ("えーとうとう来た", "えーとうとう来た"),
        ("えーとりに行く", "えーとりに行く"),
        ("んーとんでもない話", "んーとんでもない話"),
        ("へえーと感心した", "へえーと感心した"),
        ("すげえーと感動した", "すげえーと感動した"),
        ("やべえーと焦った", "やべえーと焦った"),
        ("あのーですね", "あのーですね"),
        ("あのーって言う", "あのーって言う"),
        ("んーと書類を送って", "書類を送って"),
        ("んーと答えは三つです", "答えは三つです"),
        ("んーと返事を待つ", "返事を待つ"),
        ("んーと思った", "んーと思った"),
        ("んーーと思った", "んーーと思った"),
        ("んーと聞きたいことがある", "聞きたいことがある"),
        ("えっと書いた", "えっと書いた"),
        ("えっと答えた", "えっと答えた"),
        ("えっと返した", "えっと返した"),
        ("えっと返信します", "返信します"),
        ("えーとりあえずやって", "えーとりあえずやって"),
        ("んーとりあえずやって", "んーとりあえずやって"),
        ("えーとにかく急いで", "えーとにかく急いで"),
        ("えーとても良い", "えーとても良い"),
        ("えーところで", "えーところで"),
        ("「えっとー」は消す", "「えっとー」は消す"),
        ("「あのー」は消す", "「あのー」は消す"),
        ("「んー」と言う", "「んー」と言う"),
        ("「んーと」と言う", "「んーと」と言う"),
        ("ねえーと呼ばれた", "ねえーと呼ばれた"),
        ("考えーと行動", "考えーと行動"),
        ("「えーと」は消す", "「えーと」は消す"),
        ("「えっと、これ」と話す", "「これ」と話す"),
        ("えっと .env を直して", ".env を直して"),
        ("直しました。えっと .env を開いて", "直しました。.env を開いて"),
        // 全部が言いよどみなら、元のまま
        ("えっと", "えっと"),
        ("えー、あのー。", "えー、あのー。"),
    ]
    for (input, expected) in cases { check(withoutFillers(input), expected) }
}

func testHistory() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("setsuna-test-" + UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    let wave = root.appendingPathComponent("a.wav")
    try makeWave(wave)
    let history = History(folder: root.appendingPathComponent("history", isDirectory: true))
    func names() -> [String] { ((try? files.contentsOfDirectory(atPath: history.folder.path)) ?? []).sorted() }
    func mode(_ path: String) -> Int { (try? files.attributesOfItem(atPath: path))?[.posixPermissions] as? Int ?? 0 }
    func entry(_ date: Date) -> History.Entry {
        History.Entry(date: date, seconds: 1, engine: "engine", partial: false, raw: "直す前", text: "貼った文", live: "途中")
    }

    history.prune()
    history.clear()
    check(files.fileExists(atPath: history.folder.path), false) // 残すまでは、何も作らない

    let now = Date()
    let name = try history.save(entry(now), audio: wave)
    check(names(), [name + ".flac", name + ".json"])
    check(mode(history.folder.path), 0o700)
    check(mode(history.folder.path + "/" + name + ".flac"), 0o600)
    check(mode(history.folder.path + "/" + name + ".json"), 0o600)
    check(try history.folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    check(try AVAudioFile(forReading: history.folder.appendingPathComponent(name + ".flac")).length, 16000)

    func saved() throws -> [String: Any] {
        let data = try Data(contentsOf: history.folder.appendingPathComponent(name + ".json"))
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
    check(try saved().keys.sorted(), ["date", "engine", "live", "partial", "raw", "seconds", "text", "version", "wrong"])
    check(try saved()["wrong"] as? Bool, false)
    check(history.markWrong(name), true)
    check(try saved()["wrong"] as? Bool, true)
    check(mode(history.folder.path + "/" + name + ".json"), 0o600)
    check(history.markWrong("20000101-000000-00000000"), false)

    // 期限切れは、保存するときと prune で消える。関係のないファイルは残す
    let others = ["20000101-000000-00000000.txt", "20000101-000000-memo.json", "メモ.json"]
    for other in others { try Data().write(to: history.folder.appendingPathComponent(other)) }
    let old = try history.save(entry(now.addingTimeInterval(-31 * 24 * 3600)), audio: wave)
    let recent = try history.save(entry(now.addingTimeInterval(-29 * 24 * 3600)), audio: wave)
    history.prune(now: now)
    check(names().contains(old + ".json") || names().contains(old + ".flac"), false)
    check(names().contains(recent + ".json") && names().contains(name + ".json"), true)
    let epoch = try history.save(entry(Date(timeIntervalSince1970: 0)), audio: wave)
    check(epoch.hasPrefix("19700101-000000-"), true)
    history.clear()
    check(names(), others.sorted())

    // 失敗したら、書きかけを残さない
    let failed = try? history.save(entry(now), audio: root.appendingPathComponent("無い.wav"))
    check(failed, nil)
    check(names(), others.sorted())
}

func testHasJapanese() {
    for text in ["はい。", "テスト", "漢字", "GitHubに上げて", "Vercel、それと Codex も"] { check(hasJapanese(text), true) }
    for text in ["", "。", "Vercel, Vercel, Vercel.", "GitHub。", "네", "123ー"] { check(hasJapanese(text), false) }
}

func testMentions() {
    for text in ["Vercel, Vercel, Code, Code.", "vercel."] { check(mentions(defaultWords, in: text), true) }
    for text in ["Hi.", "High.", "Okay.", "Vercels", ""] { check(mentions(defaultWords, in: text), false) }
    // 日本語と英語で使わない文字は残らない
    for (text, kept) in [("음.", "."), ("второй", ""), ("قال:", ":"), ("嗯。", "。"), ("ขอบคุณ", ""), ("Καλημέρα", ""), ("说说看", "看"),
                         ("今日は네、会議です。", "今日は、会議です。"), ("\u{1112}\u{1161}\u{11AB}", "")] {
        check(withoutForeign(text), kept)
    }
    for text in ["今日は、Vercelに上げて！", "α版と5μm、±3℃", "髙橋さんと山﨑さん、𠮷野家", "剝がす、塡補、頰、繋ぐ、時々、〆切、ヶ月", "ｶﾀｶﾅ ＡＢＣ １２", "が\u{3099}",
                 "café と naïve", "👍🏽 → ☆「」〜ー…", ""] { check(withoutForeign(text), text) }
    for (engine, builtin, kept) in [("TypeScript或。", "タイプストップ。", "TypeScript。"), ("Supabase的道理。", "スーパーベール", "Supabase。"),
                                    ("GitHub公開。", "ギットハブ後悔", "GitHub公開。"), ("GitHubを公開。", "ギットハブ", "GitHubを公開。"),
                                    ("了解。", "りょうかい", "了解。"), ("OK。", "オーケー", "OK。"), ("GitHub公開。", "", "GitHub公開。")] {
        check(withoutStrayKanji(engine, builtin: builtin), kept)
    }
    // エンジンの文より Mac 標準の文を使う組と、使わない組（どれも合成音声で実際に出た組）
    for (engine, builtin) in [("Vercel.", "うん。"), ("Vercel", "土曜日。"), ("un", "うーん。"), ("음.", "うん。"), ("Hi!", "はい。"),
                              ("Claude Code", "さように。")] {
        check(prefersBuiltin(builtin, over: engine, words: defaultWords), true)
    }
    for (engine, builtin) in [("Vercel.", "マーシャル"), ("GitHub", "GitHub"), ("Vercel ab.", "じっとハブ"), ("Ok。", "合計"),
                              ("Claude Code.", "スローズコード。"), ("Notion.", ""), ("Let's use Vercel.", "今日は雨。")] {
        check(prefersBuiltin(builtin, over: engine, words: defaultWords), false)
    }
}

func testCandidates() {
    func pairs(_ a: String, _ b: String) -> [String] { candidates(from: a, to: b).map { "\($0.heard)>\($0.written)" } }
    check(pairs("コーデックスに聞く", "Codexに聞く"), ["コーデックス>Codex"])
    check(pairs("オルカンを買う", "オルカを買う"), ["オルカン>オルカ"]) // カタカナの続きは1語
    check(pairs("digit を見る", "Git を見る"), ["digit>Git"]) // 英数字の続きは1語
    check(pairs("クロード コードで直す", "Claude Codeで直す"), ["クロード コード>Claude Code"])
    check(pairs("コーデックスとバーセル", "CodexとVercel。"), ["コーデックス>Codex", "バーセル>Vercel"])
    check(pairs("機械を作る", "機会を作る"), ["械>会"])
    check(pairs("明日行く", "明日は行く"), []) // 足しただけ
    check(pairs("明日は行く", "明日行く"), []) // 消しただけ
    check(pairs("はい、行きます。", "はい。行きます"), []) // 句読点だけ
    check(pairs("Notion AI", "NotionAI"), []) // 空白だけ
    check(pairs("コーデックス", "Codex。"), ["コーデックス>Codex"])
    check(pairs("ネクストジェイエス", "Next.js"), ["ネクストジェイエス>Next.js"])
    check(pairs("あいうえお" + String(repeating: "か", count: 16), "x"), []) // 20字超
    check(pairs("コーデックス", String(repeating: "x", count: 21)), [])
    for bad in ["a=b", "a＝b", "a、b", "a,b", "a，b", "a\nb", "#tag"] { check(pairs("コーデックス", bad), []) }
    check(pairs("バーセルとバーセル", "VercelとVercel"), ["バーセル>Vercel"]) // 同じ聞こえ方は1つ
    check(pairs("クロードコードとクロード コード", "Claude CodeとClaude Code"), ["クロードコード>Claude Code"]) // fixKey での重複排除
    check(["コー", "えーぴー", "オルカ", "械"].map { Candidate(heard: $0, written: "x").weak }, [true, true, false, true])
}

func testCandidateLimits() {
    func pairs(_ a: String, _ b: String) -> [String] { candidates(from: a, to: b).map { "\($0.heard)>\($0.written)" } }
    check(pairs("next jsで", "Next.jsで"), ["next js>Next.js"])
    check(pairs("nextjsで", "Next.jsで"), ["nextjs>Next.js"])
    check(pairs("my app macで", "my-app_macで"), ["my app mac>my-app_mac"])
    check(pairs("next", "Next."), [])
    check(pairs("foo", "-foo"), [])
    check(pairs("env", ".env"), [])
    check(pairs("ドットエンブを読む", ".envを読む"), ["ドットエンブ>.env"])
    check(pairs("dot env を読む", ".env を読む"), []) // 「dot = .」を覚えない
    check(pairs("ハイフンを入れる", "-を入れる"), [])
    check(pairs("アンダースコアイニット", "_init"), ["アンダースコアイニット>_init"])
    for (a, b) in [("10", "100"), ("2026-12", "2027-01"), ("1,000円", "2,000円"), ("１０時", "１１時")] { check(pairs(a, b), []) }
    check(pairs("GPT4を使う", "GPT-4を使う"), ["GPT4>GPT-4"])
    check(heards(of: Candidate(heard: "Codex", written: "Claude"), in: ["コーデックス": "Codex", "x": "y"]), ["Codex", "コーデックス"])
}

func testRules() {
    var booking = Booking()
    check(booking.take(), nil)
    booking.press(at: 10)
    check(booking.heldSince, 10)
    check(booking.take(), false) // 押したまま
    check(booking.take(), nil)
    booking.press(at: 10); booking.release(at: 10.1, hold: 0.35)
    check(booking.take(), true) // 短押し
    booking.press(at: 10); booking.release(at: 10.5, hold: 0.35)
    check(booking.isBooked, false) // 長押しで、始まる前に離した
    booking.press(at: 10); booking.release(at: 10.1, hold: 0.35); booking.press(at: 11)
    check(booking.isBooked, false) // もう一度押した
    booking.release(at: 11.1, hold: 0.35)
    check(booking.isBooked, false)

    // 録音が終わった直後の押しは、予約にも、次の録音にもしない（二度たたき・上限で終わったとき）
    for (byKey, quiet) in [(true, 0.3), (false, 1.0)] {
        var ended = Booking()
        ended.recordingEnded(at: 100, byKey: byKey)
        ended.press(at: 100 + quiet - 0.05)
        check([ended.isBooked, ended.ignores(at: 100 + quiet - 0.05)], [false, true])
        ended.release(at: 100 + quiet, hold: 0.35) // 使わなかった押しの離しは、何も起こさない
        check(ended.isBooked, false)
        ended.press(at: 100 + quiet + 0.05)
        check([ended.isBooked, ended.silencesResult], [true, true]) // 予約がある間は、結果の音を鳴らさない
        ended.press(at: 100 + quiet + 0.5)
        check(ended.silencesResult, false)
    }

    // 予約を押したまま始まった録音を、離したときに取り消すか（押したのは 10 秒）
    func abandons(_ started: Double?, _ released: Double) -> Bool {
        abandonsHeld(pressedAt: 10, startedAt: started, releasedAt: released, hold: 0.35)
    }
    check([abandons(nil, 10.5), abandons(nil, 10.2)], [true, false])  // 始まる前
    check(abandons(11, 11.2), true)    // 長く待って、始まってすぐ離した
    check(abandons(11, 11.5), false)   // 始まってからも押して話した
    check(abandons(10.2, 10.4), false) // 始まるまでが短い

    let a = URL(fileURLWithPath: "/a"), b = URL(fileURLWithPath: "/b"), start = Date()
    var keep = FailedKeep()
    func send(_ event: FailedKeep.Event, _ after: Double = 1, retrying: Bool = false) -> URL? {
        keep.handle(event, now: start.addingTimeInterval(after), retrying: retrying)
    }
    check(send(.newFailure(a), 0), nil)
    for event in [FailedKeep.Event.newSilent, .cancelled, .retryFailed, .tick, .newFailure(nil)] { check(send(event), nil) }
    check(keep.url, a)
    check(send(.newFailure(b), 0), a) // 入れ替わる
    check(send(.tick, 601, retrying: true), nil) // やり直しの間は消さない
    check(send(.retryFailed, 601), b) // 期限は延びない
    for event in [FailedKeep.Event.newText, .retryText, .retrySilent, .quit] {
        _ = send(.newFailure(a), 0)
        check(send(event), a)
        check(keep.url, nil)
    }
    _ = send(.newFailure(a), 0)
    check(send(.cancelled, 600), a)

    var silence = SilenceWatch()
    check([silence.update(power: -120, elapsed: 2.9), silence.update(power: -120, elapsed: 3)], [false, true])
    check([silence.update(power: -60, elapsed: 4), silence.update(power: -120, elapsed: 5)], [false, false])
    var quiet = SilenceWatch()
    check([quiet.update(power: -65, elapsed: 0), quiet.update(power: -120, elapsed: 9)], [false, false])
    check([0, 269.9, 270, 299.5, 301].map { secondsLeft(elapsed: $0, limit: 300) }, [nil, nil, 30, 1, 0])

    func notice(_ engine: Bool, _ model: Bool, _ intact: Bool, _ builtin: Bool) -> String {
        startNotice(key: "F5", engine: engine, model: model, intact: intact, builtin: builtin).text
    }
    check(notice(true, true, true, true), "F5 で話せます")
    check(notice(false, false, true, true), "モデルがありません")
    check(notice(false, true, false, true), "アプリの中身が変わっています")
    check(notice(false, true, true, false), "文字起こしエンジンが動きません")
}

func testLearnedFixes() throws {
    let before = "コーデックスとクロード コードをばーせるに出す", after = "CodexとClaude CodeをVercelに出す"
    let found = candidates(from: before, to: after)
    check(Fixer(parseWords(fixLines(found, fixes: [:]).joined(separator: "\n")).fixes).apply(to: before), after)

    // 今の「正しい書き方」を直したら、元の聞こえ方も新しい書き方になる
    let old = "オルカ = Orca\nおるか = Orca"
    let lines = fixLines([Candidate(heard: "Orca", written: "orca-cli")], fixes: parseWords(old).fixes)
    check(lines, ["Orca、おるか、オルカ = orca-cli"])
    let fixer = Fixer(parseWords(old + "\n" + lines[0]).fixes)
    check(fixer.apply(to: "オルカとおるかとOrca"), "orca-cliとorca-cliとorca-cli")

    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("setsuna-test-" + UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    let path = root.appendingPathComponent("words.txt").path
    func text() -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
    let pair = [Candidate(heard: "バーセル", written: "Vercel")]
    check(addFixes([], toFile: path), true)
    check(files.fileExists(atPath: path), false)
    check(addFixes(pair, toFile: path), true)
    check(text(), initialWords + "バーセル = Vercel\n")
    for (start, expected) in [("# 覚え書き\nCodex", "# 覚え書き\nCodex\nバーセル = Vercel\n"), ("Codex\r\n", "Codex\r\nバーセル = Vercel\n"), ("", "バーセル = Vercel\n")] {
        try start.write(toFile: path, atomically: true, encoding: .utf8)
        check(addFixes(pair, toFile: path), true)
        check(Array(text().utf8), Array(expected.utf8))
    }
    let broken = Data([0xff, 0xfe, 0x00])
    try broken.write(to: URL(fileURLWithPath: path))
    check(addFixes(pair, toFile: path), false) // 読めない中身には足さない
    check(try Data(contentsOf: URL(fileURLWithPath: path)), broken)
    try "Codex\n".write(toFile: path, atomically: true, encoding: .utf8)
    try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: path)
    check(addFixes(pair, toFile: path), false) // 書けない
    check(text(), "Codex\n")
}

/// 本物のクリップボードには触らず、テスト用の場所で確かめる。
@MainActor
func testClipboard() {
    let board = NSPasteboard(name: NSPasteboard.Name("setsuna-test-" + UUID().uuidString))
    defer { board.releaseGlobally() }
    let keeper = ClipboardKeeper(board)
    let custom = NSPasteboard.PasteboardType("local.setsuna.test")
    func put(_ text: String, extra: NSPasteboard.PasteboardType? = nil, data: Data = Data([1, 2])) {
        keeper.drop()
        board.prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if let extra { item.setData(data, forType: extra) }
        board.writeObjects([item])
    }
    func now() -> String { board.string(forType: .string) ?? "" }

    put("元", extra: custom)
    var saved = keeper.take()!
    put("話した文")
    keeper.restore(saved, count: board.changeCount, after: .seconds(60))
    keeper.restoreNow()
    check(now(), "元")
    check(board.data(forType: custom), Data([1, 2]))

    // 戻る前に次を貼っても、最初の中身が残る
    saved = keeper.take()!
    put("1つ目")
    keeper.restore(saved, count: board.changeCount, after: .seconds(60))
    saved = keeper.take()!
    put("2つ目")
    keeper.restoreNow() // 前の回の戻しは、取り下げてある
    check(now(), "2つ目")
    keeper.restore(saved, count: board.changeCount, after: .seconds(60))
    keeper.restoreNow()
    check(now(), "元")

    // 間にほかの物がコピーされたら、戻さない
    saved = keeper.take()!
    put("話した文")
    keeper.restore(saved, count: board.changeCount, after: .seconds(60))
    board.prepareForNewContents(with: .currentHostOnly)
    board.setString("ほかの物", forType: .string)
    keeper.restoreNow()
    check(now(), "ほかの物")

    // コピーの直後から戻すまでの間（貼っている間）に、ほかの物がコピーされた
    put("元")
    saved = keeper.take()!
    put("話した文")
    let count = board.changeCount
    board.prepareForNewContents(with: .currentHostOnly)
    board.setString("貼る間の物", forType: .string)
    keeper.restore(saved, count: count, after: .seconds(60))
    keeper.restoreNow()
    check(now(), "貼る間の物")
    keeper.writeBack(saved) // コピーに失敗したときは、目印を見ずに書き戻す
    check(now(), "元")

    for name in ["ConcealedType", "TransientType", "AutoGeneratedType"] {
        put("秘密", extra: NSPasteboard.PasteboardType("org.nspasteboard." + name))
        check(keeper.take() == nil, true)
    }
    put("大きい", extra: custom, data: Data(count: 50 * 1024 * 1024 + 1))
    check(keeper.take() == nil, true)
}

func testModels() throws {
    for name in ["a.gguf", "Fun-ASR-MLT-Nano-2512-Q8_0.gguf", "日本語 モデル.gguf"] { check(isModelName(name), true) }
    for name in ["", "a.bin", "a.gguf.tmp-dl", ".a.gguf", "../a.gguf", "x/a.gguf", "/tmp/a.gguf", "a..b.gguf"] {
        check(isModelName(name), false)
    }
    let other = "other.gguf"
    check(pickModel(saved: nil) { _ in true }, defaultModel)
    check(pickModel(saved: other) { _ in true }, other)
    check(pickModel(saved: other) { _ in false }, defaultModel)
    check(pickModel(saved: "../other.gguf") { _ in true }, defaultModel)

    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    try files.createDirectory(atPath: folder + "/dir.gguf", withIntermediateDirectories: true)
    defer { try? files.removeItem(atPath: folder) }
    for name in ["b.gguf", "a.gguf", "note.txt"] { files.createFile(atPath: folder + "/" + name, contents: Data()) }
    try files.createSymbolicLink(atPath: folder + "/link.gguf", withDestinationPath: folder + "/a.gguf")
    check(modelNames(in: folder), ["a.gguf", "b.gguf"])
    check(modelNames(in: folder + "/none"), [])
    for name in ["link.gguf", "dir.gguf", "none.gguf"] {
        check(pickModel(saved: name) { isRegularFile(folder + "/" + $0) }, defaultModel)
    }

    let abc = folder + "/b.gguf", before = fileStamp(folder + "/b.gguf")
    try Data("abc".utf8).write(to: URL(fileURLWithPath: abc))
    check(sha256(ofFile: abc), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    check(sha256(ofFile: folder + "/none.gguf") == nil, true)
    check(fileStamp(abc) != before, true)
    check(fileStamp(abc), fileStamp(abc))

    let sha = checkedModels[defaultModel]!
    check(isCheckedModel(name: defaultModel, sha256: sha), true)
    check(isCheckedModel(name: defaultModel, sha256: String(repeating: "0", count: 64)), false)
    check(isCheckedModel(name: other, sha256: sha), false)
    // 取得する側（setup-mac.sh）と、名前もハッシュも同じ
    let setup = try String(contentsOfFile: "../setup-mac.sh", encoding: .utf8)
    check(setup.contains("MODEL_FILE=\"\(defaultModel)\""), true)
    check(setup.contains("MODEL_SHA=\"\(sha)\""), true)

    func notice(engine: Bool, builtin: Bool) -> (text: String, detail: String) {
        startNotice(key: "F5", engine: engine, model: true, intact: true, builtin: builtin, chosen: true)
    }
    check(notice(engine: true, builtin: true).text, "F5 で話せます")
    check(notice(engine: false, builtin: true).text, "このモデルは使えません")
    check(notice(engine: false, builtin: false).detail.hasPrefix("メニューの「音声モデル」"), true)
    for builtin in [true, false] {
        let other = startNotice(key: "F5", engine: false, model: false, intact: true, builtin: builtin, others: true)
        check(other.text, "モデルを選んでください")
        check(other.detail.hasPrefix("メニューの「音声モデル」"), true)
        check(other.detail.contains("Mac 標準"), builtin)
    }
}

func testStyleForChat() {
    let cases: [(String, String)] = [
        ("了解しました。", "了解しました！"),
        ("確認してもらえますか。", "確認してもらえますか？"),
        ("了解しました。明日の会議は何時からですか。", "了解しました！明日の会議は何時からですか？"),
        ("明日で大丈夫かと思います。", "明日で大丈夫かと思います！"),
        ("本当ですか？了解！", "本当ですか？了解！"),
        ("これどうかな。", "これどうかな？"),
        ("問題ないか。", "問題ないか？"),
        ("確認してみますね。", "確認してみますね！"),
        ("今日は暖かい。", "今日は暖かい！"),
        ("ぶどう。", "ぶどう！"),
    ]
    for (input, expected) in cases { check(styleForChat(input), expected) }
    check(isChatApp("com.tinyspeck.slackmacgap"), true)
    check(isChatApp("com.hnc.Discord"), true)
    check(isChatApp("com.worksmobile.lineworks"), true)
    check(isChatApp("jp.co.worksmobile.lineworks"), true)
    check(isChatApp("com.chatwork.desktop"), true)
    check(isChatApp("com.apple.TextEdit"), false)
    check(isChatApp(nil), false)

    check(isAIOrDevApp("com.stablyai.orca"), true)
    check(isAIOrDevApp("com.example.OrcaDev"), true)
    check(isAIOrDevApp("com.anthropic.claudefordesktop"), true)
    check(isAIOrDevApp("com.microsoft.VSCode"), true)
    check(isAIOrDevApp("com.apple.Terminal"), true)
    check(isAIOrDevApp("notion.id"), true)
    check(isAIOrDevApp("com.apple.Safari"), false)
    check(isAIOrDevApp(nil), false)

    // .off: 常に false
    for id in ["com.tinyspeck.slackmacgap", "com.worksmobile.lineworks", "com.apple.Safari", "com.stablyai.orca", nil] {
        check(shouldStyleForChat(mode: .off, bundleID: id), false)
    }
    // .chatOnly: チャットアプリのみ true
    for id in ["com.tinyspeck.slackmacgap", "com.worksmobile.lineworks", "jp.co.worksmobile.lineworks", "com.chatwork.desktop"] {
        check(shouldStyleForChat(mode: .chatOnly, bundleID: id), true)
    }
    for id in ["com.apple.Safari", "com.google.Chrome", "com.stablyai.orca", "com.anthropic.claudefordesktop", nil] {
        check(shouldStyleForChat(mode: .chatOnly, bundleID: id), false)
    }
    // .exceptAI: AI・開発アプリと nil 以外は true
    for id in ["com.tinyspeck.slackmacgap", "com.worksmobile.lineworks", "com.apple.Safari", "com.google.Chrome", "com.apple.TextEdit"] {
        check(shouldStyleForChat(mode: .exceptAI, bundleID: id), true)
    }
    for id in ["com.stablyai.orca", "com.anthropic.claudefordesktop", "com.openai.chat", "com.microsoft.VSCode", "com.apple.Terminal", "notion.id", nil] {
        check(shouldStyleForChat(mode: .exceptAI, bundleID: id), false)
    }
}

func testAutoSend() {
    for id in ["com.stablyai.orca", "com.anthropic.claudefordesktop", "com.openai.chat"] {
        check(isAIChatApp(id), true)
    }
    for id in ["com.example.OrcaDev", "org.example.orca-editor", "com.apple.Terminal", "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode",
               "com.tinyspeck.slackmacgap", "com.google.Chrome", "notion.id", nil] {
        check(isAIChatApp(id), false)
    }

    // .off: 常に false
    for id in ["com.stablyai.orca", "com.anthropic.claudefordesktop", "com.openai.chat", "com.apple.Terminal", nil] {
        check(shouldAutoSend(mode: .off, bundleID: id), false)
    }
    // .aiEnter / .aiCommandEnter: AI チャットアプリのみ true
    for mode in [AutoSendMode.aiEnter, .aiCommandEnter] {
        for id in ["com.stablyai.orca", "com.anthropic.claudefordesktop", "com.openai.chat"] {
            check(shouldAutoSend(mode: mode, bundleID: id), true)
            check(shouldAutoSend(mode: mode, bundleID: id, partial: true), false)
        }
        for id in ["com.example.OrcaDev", "org.example.orca-editor", "com.apple.Terminal", "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode",
                   "com.tinyspeck.slackmacgap", "com.google.Chrome", "notion.id", nil] {
            check(shouldAutoSend(mode: mode, bundleID: id), false)
        }
    }
}

@main
struct Tests {
    @MainActor
    static func main() throws {
        testParseWords()
        testApplyFixes()
        testFillers()
        testHasJapanese()
        testMentions()
        try testHistory()
        testCandidates()
        testCandidateLimits()
        testRules()
        try testLearnedFixes()
        try testModels()
        testStyleForChat()
        testAutoSend()
        testClipboard()
        print("\(checks) 件を調べて、失敗は \(failures) 件")
        exit(failures == 0 ? 0 : 1)
    }
}

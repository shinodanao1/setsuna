// 画面やマイクが無くても決められる判断（次の録音の予約・失敗した録音を残すか・無音や残り時間の知らせ）。
import CryptoKit
import Foundation

/// 文字起こし中に話すキーを押したときの、次の録音の予約。時刻は秒。
struct Booking {
    private var pressedAt: Double?
    private var released = false
    private var quietUntil = -Double.infinity
    var isBooked: Bool { pressedAt != nil }
    /// 予約がある間は、前の回の結果の音を鳴らさない（次の録音の頭に重なるため）。
    var silencesResult: Bool { isBooked }

    /// 録音が終わった直後の押しは使わない。キーで終えたときは二度たたき、上限や中断で終わったときは
    /// 終えようとして押した分を、次の録音にしないため。
    mutating func recordingEnded(at time: Double, byKey: Bool) { quietUntil = time + (byKey ? 0.3 : 1) }
    func ignores(at time: Double) -> Bool { time < quietUntil }
    /// まだ押したままの予約の、押した時刻。
    var heldSince: Double? { released ? nil : pressedAt }

    /// もう一度押したら、取り消し。
    mutating func press(at time: Double) {
        if ignores(at: time) { return }
        if isBooked { return clear() }
        pressedAt = time
        released = false
    }

    /// 長押しのまま、始まる前に離したらやめる。短押しなら「もう一度で終了」の形で残す。
    mutating func release(at time: Double, hold: Double) {
        guard let pressedAt, !released else { return }
        if time - pressedAt >= hold { clear() } else { released = true }
    }

    /// 予約があれば、キーをもう離したか。取り出した予約は消える。
    mutating func take() -> Bool? {
        defer { clear() }
        return isBooked ? released : nil
    }

    mutating func clear() { pressedAt = nil }
}

/// 予約を押したまま始まった録音は、離したら取り消すか。startedAt が nil なら、まだ始まっていない。
/// 始まる前に長押しを離した・長く押して待ち、始まってすぐ離した（話していない）ときに取り消す。
func abandonsHeld(pressedAt: Double, startedAt: Double?, releasedAt: Double, hold: Double) -> Bool {
    guard let startedAt else { return releasedAt - pressedAt >= hold }
    return startedAt - pressedAt >= hold && releasedAt - startedAt < hold
}

/// 文字にできなかった回の録音。1件だけ、期限まで残す。
struct FailedKeep {
    static let lifetime: TimeInterval = 600

    enum Event {
        case newText, newSilent, newFailure(URL?) // nil は、残さない回（パスワードの入力中）
        case retryText, retrySilent, retryFailed, cancelled, tick, quit
    }

    private(set) var url: URL?
    private var until = Date.distantPast

    /// 起きたことを伝える。返すのは、消すファイル。retrying は、やり直している最中（期限が来ても消さない）。
    mutating func handle(_ event: Event, now: Date = Date(), retrying: Bool = false) -> URL? {
        switch event {
        case .newText, .retryText, .retrySilent, .quit: return drop()
        case .newFailure(let new?):
            defer { url = new; until = now.addingTimeInterval(Self.lifetime) }
            return url
        case .newFailure(nil), .newSilent, .retryFailed, .cancelled, .tick:
            return !retrying && now >= until ? drop() : nil
        }
    }

    private mutating func drop() -> URL? {
        defer { url = nil }
        return url
    }
}

/// 録音を始めてから、マイクから何も来ていないかを見る。小さな声や話す前の間では出ないよう、水準はごく低い。
struct SilenceWatch {
    static let floor: Float = -70 // dBFS。silenceRMS（約 -54）より十分低い
    static let wait = 3.0
    private var heard = false

    /// 知らせを出すなら true。一度でも音が来たら、もう出さない。
    mutating func update(power: Float, elapsed: Double) -> Bool {
        if power > Self.floor { heard = true }
        return !heard && elapsed >= Self.wait
    }
}

/// 録音の残りが30秒を切ったら、その秒数。
func secondsLeft(elapsed: Double, limit: Double) -> Int? {
    let left = limit - elapsed
    return left <= 30 ? max(0, Int(left.rounded(.up))) : nil
}

/// 何も選んでいないときや、選んだ物が使えないときのモデル。
let defaultModel = "Fun-ASR-MLT-Nano-2512-Q8_0.gguf"
/// 中身を確かめてあるモデルの、ファイル名と SHA-256。既定の値は setup-mac.sh と同じ。
let checkedModels = [defaultModel: "d12476d8d9f2baa0ebf738fa955fa05ed33a654f1567289033a810c45d9d9002"]

/// models の中のファイルとして使ってよい名前か。フォルダの外を指せる名前や、隠しファイルは使わない。
func isModelName(_ name: String) -> Bool {
    name.hasSuffix(".gguf") && !name.hasPrefix(".") && !name.contains("/") && !name.contains("..")
}

/// 保存してある名前から、使うモデルを決める。isFile は、models にその名前の普通のファイルがあるか。
func pickModel(saved: String?, isFile: (String) -> Bool) -> String {
    guard let saved, isModelName(saved), isFile(saved) else { return defaultModel }
    return saved
}

/// 名前とハッシュの両方が、表と同じか。
func isCheckedModel(name: String, sha256: String) -> Bool { checkedModels[name] == sha256 }

/// ファイルの SHA-256。大きいので少しずつ読む。画面を止めないよう裏で呼ぶ。読めなければ nil。
func sha256(ofFile path: String) -> String? {
    guard let file = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? file.close() }
    var hash = SHA256()
    do {
        while try autoreleasepool(invoking: {
            guard let part = try file.read(upToCount: 1 << 20), !part.isEmpty else { return false }
            hash.update(data: part)
            return true
        }) {}
    } catch { return nil }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

/// ファイルがあって、シンボリックリンクでもフォルダでもないか（リンクはたどらずに見る）。
func isRegularFile(_ path: String) -> Bool {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType == .typeRegular
}

/// 同じファイルかを見分ける印（場所・大きさ・更新日時）。中身が変われば変わる。
func fileStamp(_ path: String) -> String {
    let info = try? FileManager.default.attributesOfItem(atPath: path)
    let changed = (info?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    return "\(path)/\((info?[.size] as? Int) ?? 0)/\(changed)"
}

/// folder に置いてある、選べるモデルの名前。
func modelNames(in folder: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
        .filter { isModelName($0) && isRegularFile(folder + "/" + $0) }.sorted()
}

/// 起動やモデルの切り替えで、準備運動が済んだあとの知らせ。エンジンが動かなくても、Mac 標準の認識があれば話せる。
/// chosen は、既定ではないモデルを使っているとき。others は、既定のモデルが無く、ほかのモデルは置いてあるとき。
func startNotice(key: String, engine: Bool, model: Bool, intact: Bool, builtin: Bool,
                 chosen: Bool = false, others: Bool = false) -> (text: String, detail: String) {
    if engine { return ("\(key) で話せます", "") }
    if !model, others {
        let next = "メニューの「音声モデル」から、使う物を選んでください"
        return ("モデルを選んでください", builtin ? next + "。それまでは Mac 標準の認識を使います" : next)
    }
    let cause = !model ? "モデルがありません" : !intact ? "アプリの中身が変わっています"
        : chosen ? "このモデルは使えません" : "文字起こしエンジンが動きません"
    let fix = chosen && model && intact ? "メニューの「音声モデル」で選び直してください" : "入れ直してください"
    return builtin ? (cause, "\(key) で話せます（予備の Mac 標準の認識を使います）")
                   : (cause, fix + "。Mac 標準の認識も使えないので、文字にできません")
}

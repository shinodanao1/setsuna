// よく使う単語（words.txt）。1行に1つ。空行と # 始まりは無視。
//   Codex                          … 聞き取りの手がかりとして、エンジンに渡す単語（上から10個まで）
//   コーデックス、コーテックス = Codex … 聞き取ったあとに、左の書き方を右に直す（エンジンには渡さない）
import Foundation

/// エンジンに渡す単語の上限。モデルが毎回読むので、増やすほど待ちが長くなる（7秒の声で、100個 +0.2秒・400個 +0.9秒）。
/// 直し方の行は文字の置き換えだけなので、上限は要らない（1万行でも、直すのは 0.004秒）。
let maxWords = 10

let defaultWords = ["GitHub", "Claude Code", "Codex", "Notion", "Vercel", "Supabase"]

/// words.txt が無いときに、最初に入れる中身。
let initialWords = "# 1行に1語（\(maxWords)個まで）。保存すると、次に話すときから使われます\n" + defaultWords.joined(separator: "\n")
    + "\n\n# 決まって違う書き方になる言葉は「出てくる書き方 = 正しい書き方」で直せます（何行でも）\nコーデックス = Codex\n"

/// words.txt の中身を、渡す単語と直し方に分ける。渡す単語が無いと誤りが増えるので、無ければ最初の単語を使う。
/// ignored は、上限を超えたので渡さない単語の数。
func parseWords(_ text: String) -> (words: [String], fixes: [String: String], ignored: Int) {
    var words: [String] = [], fixes: [String: String] = [:]
    for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) })
    where !line.isEmpty && !line.hasPrefix("#") {
        guard let equal = line.firstIndex(where: { "=＝".contains($0) }) else {
            if !words.contains(line) { words.append(line) }
            continue
        }
        let written = line[line.index(after: equal)...].trimmingCharacters(in: .whitespaces)
        for heard in line[..<equal].split(whereSeparator: { "、,，".contains($0) }).map({ fixKey(String($0)) })
        where !heard.isEmpty && !written.isEmpty { fixes[heard] = written }
    }
    return (words.isEmpty ? defaultWords : Array(words.prefix(maxWords)), fixes, max(0, words.count - maxWords))
}

/// 空白と大文字・小文字の違いを無くした形（「クロード コード」と「クロードコード」を同じに扱う）。
func fixKey(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace }.lowercased() }

/// カタカナか英数字なら、その文字の集まり。この続きの途中には、直し方を当てない。
func runClass(_ c: Character) -> String? {
    ["[ァ-ヺー]", "[A-Za-z0-9]"].first { String(c).range(of: $0, options: .regularExpression) != nil }
}

/// 聞き間違いを直す。長いものから1回だけ当てる（直した結果を、もう一度直さない）。
/// 「オルカ」で「オルカン」まで変えないよう、カタカナや英数字の途中には当てない。
/// 「next」で「Next.js」まで変えないよう、英数字とつながる「. - _」の隣にも当てない（文の終わりの点の前には当てる）。
/// 正規表現は作るときに1回だけ組み立てて、使い回す。
struct Fixer: Sendable {
    private let fixes: [String: String]
    private let regex: NSRegularExpression?

    init(_ fixes: [String: String]) {
        self.fixes = fixes
        let patterns = fixes.keys.sorted { ($0.count, $0) > ($1.count, $1) }.map { heard in
            (runClass(heard.first!).map { "(?<!\($0))" + ($0 == runClass("a") ? "(?<!\($0)[._-])" : "") } ?? "")
                + heard.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s*")
                + (runClass(heard.last!).map { "(?!\($0))" + ($0 == runClass("a") ? "(?![._-]\($0))" : "") } ?? "")
        }
        regex = fixes.isEmpty ? nil : try? NSRegularExpression(pattern: patterns.joined(separator: "|"), options: .caseInsensitive)
    }

    /// 日本語の単語の間の空白も詰める。直した先に書いてある空白（「= Claude Code」など）は残す。
    func apply(to text: String) -> String {
        guard let regex else { return withoutGaps(text) }
        let normalized = text.precomposedStringWithCanonicalMapping
        var result = normalized
        for match in regex.matches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)).reversed() {
            guard let range = Range(match.range, in: normalized), let written = fixes[fixKey(String(normalized[range]))],
                  let target = Range(match.range, in: result) else { continue }
            result.replaceSubrange(target, with: written.replacingOccurrences(of: " ", with: keptSpace))
        }
        return withoutGaps(result).replacingOccurrences(of: keptSpace, with: " ")
    }
}

private let keptSpace = "\u{E000}" // 詰めない空白の目印（文字の割り当てが無い番号）

/// 音声モデルは「昨日 お 願い した」のように、単語ごとに空白を入れて返すことがある。
/// 日本語の文字か記号に触れている空白を消す（「Claude Code」のような、英数字どうしの間は残す）。
func withoutGaps(_ text: String) -> String {
    let japanese = "[ぁ-ゖァ-ヺー一-鿿々〆、。，．！？「」『』（）・…〜～]"
    return text.replacingOccurrences(of: "(?<=\(japanese))\\s+|\\s+(?=\(japanese))", with: "", options: .regularExpression)
}

/// ひらがな・カタカナが1文字だけか（「は。」など。Mac 標準の認識が、声の無い録音から作る）。
func isLoneKana(_ text: String) -> Bool {
    text.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        .range(of: "^[ぁ-ゖァ-ヺ]$", options: .regularExpression) != nil
}

/// エンジンの「Hi!」「Hai!」「Aye.」が、日本語の「はい」の聞き違いか（Mac 標準の認識は「はい」と聞いた）。
func isHiForHai(_ engine: String, builtin: String) -> Bool {
    let marks = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
    return ["hi", "hai", "aye"].contains(engine.trimmingCharacters(in: marks).lowercased()) && builtin.trimmingCharacters(in: marks) == "はい"
}

// 「えっと」などの言いよどみ。意味を変えないよう、消すのは次の物だけ（「まあ」「なんか」「その」は残す）。
// どこにあっても消す: えっと・えーと・えーっと・あのー・んー（んー は、文の頭か区切りの直後だけ）。
//   ただし「へえっと」「げえっと」「おえーと」のような声の擬態と、「あのーと言った」のような「あのー」に「と」が続くもの、
//   「えっと思った」のような引用の「と」、「」で囲んだ物、「ねえーと」「考えーと」のような語の続き、
//   「えーとりあえず」のように「と」が次の語の頭のものは残す（迷う形は、消さずに残す）。
//   「えっとね」「えっとですね」は直後が句読点・空白・文末のときだけ消す。
// 前が文の頭か句読点で、直後も句読点のときだけ消す: えー・ええと・あの・あのう・えと・うーん（うーん は、文の終わりでも消す。「うん」「ううん」は返事なので残す）。
private let fillers: NSRegularExpression = {
    let long = "[ーぉ〜～]"
    let atStart = #"(?<![^、，,。．.！？!?\s「（][ 　]{0,2})"#
    let quoted = "(?!思|おも|驚|おどろ|言|い[うっいわえ]|聞(?!きたい)|叫|呼|答え[たてるらよなま]|書[いかきくけこ]|返[さしすせそっ]|しか(?!し)|な[るっり]|し[たて]|する|か|ね|です"
        + "|りあえず|にかく|もかく|にも|ても|ころ|きどき|もだち|くに|くべつ|っ|んで|うとう|うぜん|ちゅう|どい|どけ|まっ|まら|おり|りに)" // とりあえず・とにかく・とても など
    let unquoted = "(?!\(long)*[」』])"
    let patterns = [
        "(?<![ねえへうげめべぶぐおこひ])え[えー〜～]*っと(?:です)?ね(?=[、，,。．.！？!?\\s]|$)",
        "(?:(?<![ねえへうげめべぶぐおこひ])え[えー〜～]*っと|(?<![ねえへうげめべぶぐおこひふい一-鿿々])え[えー〜～]*[ー〜～]と)(?:\(long)+|\(quoted))\(unquoted)",
        "あのう*[ー〜～]++(?![ 　]*(?:ね|です|って|と))\(unquoted)",
        "\(atStart)んー++(?:っ?と\(quoted)|(?![っとん]))\(unquoted)",
        "\(atStart)(?:えー+|ええと|あのう|あの|えと)(?=[ 　]*[、，,。．])",
        "\(atStart)う[ー〜～]+ん[ー〜～]*(?:っ?と[ー〜～]*)?(?=[ 　]*(?:[、，,。．](?![」』])|$))",
    ]
    return try! NSRegularExpression(pattern: patterns.joined(separator: "|")) // 決まった形なので、失敗しない
}()

/// ひらがな・カタカナ・漢字が1文字でもあるか。
func hasJapanese(_ text: String) -> Bool {
    text.range(of: "[ぁ-ゖァ-ヺ一-鿿々]", options: .regularExpression) != nil
}

/// 日本語と英語で使わない文字。ハングル・キリル文字・アラビア文字など。ギリシャ文字は、α や μ の1文字だけなら残す。
private let foreignLetters = try! NSRegularExpression( // 決まった形なので、失敗しない
    pattern: #"[[\p{L}\p{M}]&&[^\p{Latin}\p{Han}\p{Hiragana}\p{Katakana}\p{Common}\p{Inherited}\p{Greek}]]|\p{Greek}{2,}"#)
private let chineseEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
    CFStringEncoding(CFStringEncodings.EUC_CN.rawValue)))

/// 日本語と英語で使わない文字を取り除く。無ければ元の文と同じ。
/// 「说」「们」のような中国語だけの漢字は、中国の文字コードにあって日本の文字コードに無いことで見分ける。
func withoutForeign(_ text: String) -> String {
    foreignLetters.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "").filter {
        !("一"..."鿿").contains($0) || String($0).canBeConverted(to: .shiftJIS) || !String($0).canBeConverted(to: chineseEncoding)
    }
}

/// 「TypeScript或。」のように、英語の後ろへ中国語らしい漢字が付いた文から、漢字を取り除く。
/// かなが1文字も無く、Mac 標準の文（builtin）にも漢字が無いときだけ。「GitHub公開」のような日本語は、標準も漢字で書くので残る。
func withoutStrayKanji(_ engine: String, builtin: String) -> String {
    func has(_ letters: String, _ text: String) -> Bool { text.range(of: letters, options: .regularExpression) != nil }
    guard has("[A-Za-z]", engine), !has("[ぁ-ゖァ-ヺ]", engine), has("[ぁ-ゖァ-ヺ]", builtin), !has("[一-鿿々]", builtin) else { return engine }
    return engine.replacingOccurrences(of: "[一-鿿々]", with: "", options: .regularExpression)
}

/// 渡した単語のどれか（「Claude Code」なら Claude か Code）が、文の中にあるか。
func mentions(_ words: [String], in text: String) -> Bool {
    !wordParts(words.joined(separator: " ")).isDisjoint(with: wordParts(text))
}

func wordParts(_ text: String) -> Set<String> {
    Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
}

/// エンジンの文に日本語が無いとき、Mac 標準の文（builtin）のほうを使うか。
/// 短い「うん」「ううん」を、エンジンは「un」や、渡した単語（「Vercel」など）と書くことがある。
/// 本当に単語を話した声なら、Mac 標準もカタカナか英字で書く（合成音声40本で確認）。
func prefersBuiltin(_ builtin: String, over engine: String, words: [String]) -> Bool {
    if isHiForHai(engine, builtin: builtin) { return true }
    let heard = builtin.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
    if ["うん", "ううん", "うーん", "うーうん"].contains(heard) { return true }
    return wordParts(engine).isSubset(of: wordParts(words.joined(separator: " "))) && hasJapanese(heard)
        && heard.range(of: "[ァ-ヺA-Za-zＡ-Ｚａ-ｚ]", options: .regularExpression) == nil
}

/// 言いよどみを消して、残った句読点と空白を整える。全部が言いよどみなら、元の文を返す。
func withoutFillers(_ text: String) -> String {
    let commas: Set<Character> = ["、", "，", ","], ends: Set<Character> = ["。", "．", ".", "！", "？", "!", "?"]
    var result = "", at = text.startIndex
    func skipSpaces() { while at < text.endIndex, text[at].isWhitespace { at = text.index(after: at) } }
    func startsWord(_ i: String.Index) -> Bool { // 「.env」のような、語の始まりの点
        let next = text.index(after: i)
        return text[i] == "." && next < text.endIndex && text[next].isASCII && text[next].isLetter
    }
    func trimEnd() { while result.last?.isWhitespace == true { result.removeLast() } }
    for match in fillers.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        guard let range = Range(match.range, in: text), range.lowerBound >= at else { continue }
        result += text[at..<range.lowerBound]
        at = range.upperBound
        skipSpaces()
        let before = result.last { !$0.isWhitespace }
        let afterComma = before.map { commas.contains($0) } ?? false
        if at == text.endIndex { // 文の終わり。前に残る「、」も取る
            trimEnd()
            if afterComma { result.removeLast() }
        } else if commas.contains(text[at]) { // 言いよどみの後ろの「、」は一緒に消す
            at = text.index(after: at)
            skipSpaces()
        } else if ends.contains(text[at]), !startsWord(at) {
            trimEnd()
            if before.map({ ends.contains($0) }) ?? true { // 言いよどみだけの文は「。」ごと消す
                at = text.index(after: at)
                skipSpaces()
            } else if afterComma {
                result.removeLast()
            }
        }
    }
    result += text[at...]
    result = result.trimmingCharacters(in: .whitespaces)
    return result.contains { $0.isLetter || $0.isNumber } ? result : text
}

/// 句点変換の適用範囲。
enum ChatStyleMode: String, CaseIterable {
    case off
    case chatOnly
    case exceptAI

    var label: String {
        switch self {
        case .off: "オフ"
        case .chatOnly: "チャットアプリのみ"
        case .exceptAI: "AI・開発アプリ以外すべて"
        }
    }
}

/// チャットアプリとして扱う Bundle ID。
let chatAppBundleIDs: Set<String> = [
    "com.tinyspeck.slackmacgap",
    "com.microsoft.teams2",
    "com.microsoft.teams",
    "jp.naver.line.mac",
    "com.hnc.Discord",
    "com.worksmobile.lineworks",
    "jp.co.worksmobile.lineworks",
    "com.chatwork.desktop",
]

/// AI・開発アプリとして扱う Bundle ID（exceptAI モードで句点変換を除外する対象）。
let aiOrDevAppBundleIDs: Set<String> = [
    "com.stablyai.orca",
    "com.anthropic.claudefordesktop",
    "com.openai.chat",
    "com.todesktop.230313mzl4w4u92",
    "com.microsoft.VSCode",
    "com.apple.Terminal",
    "com.googlecode.iterm2",
    "com.mitchellh.ghostty",
    "dev.warp.Warp-Stable",
    "com.apple.dt.Xcode",
    "notion.id",
]

func isChatApp(_ bundleID: String?) -> Bool {
    guard let bundleID else { return false }
    return chatAppBundleIDs.contains(bundleID)
}

func isAIOrDevApp(_ bundleID: String?) -> Bool {
    guard let bundleID else { return false }
    return aiOrDevAppBundleIDs.contains(bundleID) || bundleID.lowercased().contains("orca")
}

func shouldStyleForChat(mode: ChatStyleMode, bundleID: String?) -> Bool {
    switch mode {
    case .off: return false
    case .chatOnly: return isChatApp(bundleID)
    case .exceptAI:
        guard let id = bundleID else { return false }
        return !isAIOrDevApp(id)
    }
}

private let questionEndings = [
    "でしょうかね", "でしょうか", "ですかね", "ますかね", "ませんか", "ましたか", "でしたか",
    "ですか", "ますか", "ないか", "いいか", "あるか", "いるか", "のかね", "のか",
    "だっけ", "っけ", "かなあ", "かなぁ", "かな", "かしら", "なの", "どうですか", "どうかな",
]

/// チャット向けに「。」を「？」または「！」へ変換する。すでに「？」「！」の部分はそのまま残す。
func styleForChat(_ text: String) -> String {
    guard text.contains("。") else { return text }
    var result = ""
    var segment = ""
    for ch in text {
        if ch == "。" {
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            let isQuestion = questionEndings.contains { trimmed.hasSuffix($0) }
            result += segment
            result.append(isQuestion ? "？" : "！")
            segment = ""
        } else {
            segment.append(ch)
        }
    }
    result += segment
    return result
}

/// 貼り付け後の自動送信モード。
enum AutoSendMode: String, CaseIterable {
    case off
    case aiEnter
    case aiCommandEnter

    var label: String {
        switch self {
        case .off: "オフ"
        case .aiEnter: "AI チャットのみ（Enter）"
        case .aiCommandEnter: "AI チャットのみ（⌘+Enter）"
        }
    }
}

/// 自動送信の対象とする AI チャットアプリの Bundle ID（ターミナル・エディタ・Slack・ブラウザ・Notion は含めない）。
let aiChatAppBundleIDs: Set<String> = [
    "com.stablyai.orca",
    "com.anthropic.claudefordesktop",
    "com.openai.chat",
]

func isAIChatApp(_ bundleID: String?) -> Bool {
    guard let id = bundleID else { return false }
    return aiChatAppBundleIDs.contains(id)
}

func shouldAutoSend(mode: AutoSendMode, bundleID: String?, partial: Bool = false) -> Bool {
    guard !partial else { return false } // 聞き取れなかった箇所があれば、貼り付けて確認を待つ
    switch mode {
    case .off: return false
    case .aiEnter, .aiCommandEnter: return isAIChatApp(bundleID)
    }
}

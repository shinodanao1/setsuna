// 直前の文を直したところから、words.txt の直し方を作る。ここは計算と追記だけで、画面は App.swift。
import Foundation

/// 直し方の候補。weak は、別の文まで変える恐れがあるので、最初はチェックを外す物。
struct Candidate: Equatable {
    let heard: String
    let written: String
    var weak: Bool {
        let letters = heard.filter { !$0.isWhitespace }
        return letters.count <= 2 || String(letters).range(of: "^[ぁ-ゖー]+$", options: .regularExpression) != nil
    }
}

private let maxCandidate = 20
private let marks: Set<Character> = ["、", "。", "，", "．", ",", "！", "？", "!", "?", "…"]

private let joints: Set<Character> = [".", "-", "_"]

/// カタカナの続き・英数字の続きは1語、ほかは1文字（Fixer はカタカナや英数字の途中に当たらないため）。
/// 英数字にはさまれた「. - _」も1語に含める（Next.js）。空白では繋がない。
private func pieces(_ text: String) -> [String] {
    let letters = Array(text)
    func alnum(_ i: Int) -> Bool { letters.indices.contains(i) && runClass(letters[i]) == runClass("a") }
    var result: [String] = [], last: String?
    for (i, c) in letters.enumerated() {
        let run = joints.contains(c) && alnum(i - 1) && alnum(i + 1) ? runClass("a") : runClass(c)
        if run != nil, run == last { result[result.count - 1].append(c) } else { result.append(String(c)) }
        last = run
    }
    return result
}

/// 直す前と後で違う所を、直し方の候補にする。足しただけ・消しただけ・句読点や空白だけの違いは入れない。
func candidates(from before: String, to after: String) -> [Candidate] {
    let old = pieces(before), new = pieces(after)
    var removed: Set<Int> = [], inserted: Set<Int> = []
    for change in new.difference(from: old) {
        switch change {
        case .remove(let offset, _, _): removed.insert(offset)
        case .insert(let offset, _, _): inserted.insert(offset)
        }
    }
    var result: [Candidate] = []
    var heard = "", written = "", gap = ""
    func close() {
        defer { heard = ""; written = ""; gap = "" }
        guard !(heard + written).contains(where: \.isNewline) else { return }
        func trimmed(_ s: String) -> String {
            String(s.drop { $0.isWhitespace || marks.contains($0) }.reversed()
                .drop { $0.isWhitespace || marks.contains($0) }.reversed())
        }
        func bare(_ s: String) -> String { s.filter { !$0.isWhitespace && !marks.contains($0) } }
        // 端の「. - _」を除くと同じ語（next = Next.）は、言い直しではない
        func onlyJoints(_ a: String, _ b: String) -> Bool {
            func word(_ s: String) -> String {
                fixKey(bare(String(s.drop(while: joints.contains).reversed().drop(while: joints.contains).reversed())))
            }
            let jointed = [a, b].contains { $0.first.map(joints.contains) == true || $0.last.map(joints.contains) == true }
            return jointed && word(a) == word(b)
        }
        let pair = Candidate(heard: trimmed(heard), written: trimmed(written))
        let sides = [pair.heard, pair.written]
        // 記号だけの側があると（dot = .）、別の文まで壊す
        guard sides.allSatisfy({ $0.contains(where: { $0.isLetter || $0.isNumber }) && $0.count <= maxCandidate && !$0.hasPrefix("#")
                  && !$0.contains(where: { "=＝、,，".contains($0) }) }),
              bare(pair.heard) != bare(pair.written),
              // 数字だけの聞こえ方は、金額や日付まで変えてしまう
              pair.heard.range(of: "^[0-9０-９.,\\-_\\s]+$", options: .regularExpression) == nil,
              !onlyJoints(pair.heard, pair.written),
              !result.contains(where: { fixKey($0.heard) == fixKey(pair.heard) }) else { return }
        result.append(pair)
    }
    var i = 0, j = 0
    while i < old.count || j < new.count {
        let gone = removed.contains(i), came = inserted.contains(j)
        if gone || came {
            if !gap.isEmpty { heard += gap; written += gap; gap = "" }
            if gone { heard += old[i]; i += 1 } else { written += new[j]; j += 1 }
        } else {
            // 空白をはさんだ違いは、1つにまとめる（「クロード コード → Claude Code」を2つに分けない）
            if !(heard + written).isEmpty, old[i].allSatisfy(\.isWhitespace) { gap += old[i] } else { close() }
            i += 1
            j += 1
        }
    }
    close()
    return result
}

/// この直し方で置き換える聞こえ方。Fixer は直した結果を再び直さないので、聞こえ方が今の「正しい書き方」と同じなら、
/// その行の聞こえ方も一緒に向け直す。
func heards(of pair: Candidate, in fixes: [String: String]) -> [String] {
    let key = fixKey(pair.heard)
    return [pair.heard] + fixes.filter { fixKey($0.value) == key && $0.key != key }.keys.sorted()
}

/// words.txt に足す行（同じ聞こえ方は、後の行が勝つ）。
func fixLines(_ chosen: [Candidate], fixes: [String: String]) -> [String] {
    var table = fixes
    return chosen.map { pair in
        let all = heards(of: pair, in: table)
        for heard in all { table[fixKey(heard)] = pair.written }
        return all.joined(separator: "、") + " = " + pair.written
    }
}

/// words.txt の末尾に直し方を足す。今の中身は書き直さない。読めない・書けないときは、何も変えず false。
func addFixes(_ chosen: [Candidate], toFile path: String) -> Bool {
    guard !chosen.isEmpty else { return true }
    let url = URL(fileURLWithPath: path)
    do {
        // 何も無いときだけ、最初の中身で作る（読めないファイルや切れたリンクは、置き換えない）
        if (try? FileManager.default.attributesOfItem(atPath: path)) == nil {
            let lines = fixLines(chosen, fixes: parseWords(initialWords).fixes)
            try (initialWords + lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            return true
        }
        guard let text = String(data: try Data(contentsOf: url), encoding: .utf8) else { return false }
        let start = text.isEmpty || text.last?.isNewline == true ? "" : "\n"
        let added = start + fixLines(chosen, fixes: parseWords(text).fixes).joined(separator: "\n") + "\n"
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data(added.utf8))
        return true
    } catch {
        return false
    }
}

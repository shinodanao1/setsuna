// Setsuna: F5（hidutil で F18 に変換済み）を押して話すと、文字がカーソルの所に入る常駐アプリ。
// 必要な許可はマイクと、⌘V を代わりに押すための許可。後者が無ければ、コピーまでで止まる。
// その許可で行うのは paste() の ⌘V 1回だけ。ほかのアプリの画面や入力は読まない（表示を出す画面を選ぶため、窓の位置だけは見る）。
// 録音は一時ファイルに置き、文字にしたら消す。文字はクリップボードと、直近1件だけメモリに残る。
// 貼る前にコピーしてあった物は、許可があるときだけ読んでメモリに控え、貼ったあとに戻す（Clipboard.swift）。
// 文字にできなかった回の録音だけは、やり直せるように最長10分残す。
// メニューで「話した内容を残す」をオンにしたときだけ、声と文をこの Mac の中に30日残す（History.swift）。
import AppKit
import Carbon.HIToolbox
import OSLog

let maxAnswerBytes = 1 << 20  // エンジンの答えの上限（5分話しても数KB）
let holdSeconds = 0.35        // これ以上押していたら「離すと終了」
let maxSeconds = 300.0        // 録音の上限
let minSeconds = 0.3          // これより短い録音は文字にしない
let silenceRMS: Float = 0.002 // 0.1 秒ごとの音量がこれ未満なら音なし（約 -54 dBFS）
let minLoudSteps = 3          // 音のある 0.1 秒がこれより少なければ無音。始まりの合図の音（約0.05秒）やキーの音だけの録音を除く
let supportPath = NSHomeDirectory() + "/Library/Application Support/Setsuna"
let modelsPath = supportPath + "/models"
/// いま使うモデルの名前（Rules.swift の pickModel）。メニューで選んだ物は UserDefaults の model に残る。
var modelName: String {
    pickModel(saved: UserDefaults.standard.string(forKey: "model")) { isRegularFile(modelsPath + "/" + $0) }
}
/// 話すキーの候補。F5 は hidutil で F18 に変わって届く。
let talkKeys: [(name: String, code: Int, modifiers: Int)] = [
    ("F5", kVK_F18, 0), ("⌃⌥スペース", kVK_Space, controlKey | optionKey), ("⌥スペース", kVK_Space, optionKey),
]

/// かかった時間の記録。ここに話した文は出さない。見方: /usr/bin/log show --last 1d --predicate 'subsystem == "local.setsuna"'
let timing = Logger(subsystem: "local.setsuna", category: "timing")

// MARK: - 起動

@main
struct Main {
    @MainActor
    static func main() {
        signal(SIGPIPE, SIG_IGN) // 死んだエンジンへ書いても、アプリは落ちないように
        let args = Array(CommandLine.arguments.dropFirst())
        let app = NSApplication.shared
        switch args.first {
        case "--transcribe":
            guard args.count == 2 else { usage() }
            Task {
                let saved = savedWords()
                let drop = UserDefaults.standard.object(forKey: "dropFillers") as? Bool ?? true // メニューの設定と同じ
                switch await transcribe(URL(fileURLWithPath: args[1]), engine: Engine(words: saved.words),
                                        words: saved.words, fixer: saved.fixer,
                                        dropFillers: drop) {
                case .text(let text, _, let engine, let partial):
                    print("\(engine)\(partial ? "（一部）" : ""): \(text)"); exit(0)
                case .silent: print("無音または短すぎます"); exit(3)
                case .failed: print("文字にできませんでした"); exit(1)
                }
            }
            dispatchMain()
        case nil:
            let delegate = App()
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            withExtendedLifetime(delegate) { app.run() }
        default:
            usage()
        }
    }

    static func usage() -> Never {
        print("使い方: Setsuna [--transcribe <音声ファイル>]")
        exit(2)
    }
}

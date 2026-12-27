// 入力している画面の下に出す、小さな白い札。準備中は灰色の点、録音中は声に合わせて跳ねる赤い波、文字にしている間は青く流れる波、済んだら緑の印。
// 黒い札はダークモードの画面に埋もれて見えなかったので、地は白にし、明るい画面でも分かるよう波の色・ふち・影で目立たせる。
// 話している間は、途中の文字も波の横に流す（メニューで切れる）。それ以外に言葉を出すのは、本人が何かする必要があるときだけ。メニューバーの印は切り欠きに隠れることがあるので、これは要る。
// クリックは素通しで、入力中のアプリから操作を奪わない。許可は要らない。
import AppKit
import Combine
import SwiftUI
import OSLog

enum HUDContent: Equatable {
    case starting, recording, working, done
    case message(String, detail: String = "", symbol: String = "mic.fill")
}

@MainActor
final class HUD {
    private let model = HUDModel()
    private var hiding: DispatchWorkItem?
    /// 窓の大きさは変えない（中の札だけが動く）。変えるたびに描き直しが入って、動きが引っかかるため。
    private static let size = NSSize(width: 680, height: 110)
    private var panel: NSPanel?
    private var checkDisplay = false
    private var screenChanges: AnyCancellable?
    private var retriedScreen = false

    init() {
        let workspace = NSWorkspace.shared.notificationCenter
        screenChanges = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.didWakeNotification),
                   workspace.publisher(for: NSWorkspace.screensDidWakeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.resetPanel() }
    }

    /// 復帰・画面変更のときは表示内容と消す時刻を保ち、窓だけを作り直す。待機中なら次に出すまで作らない。
    private func resetPanel() {
        panel?.orderOut(nil)
        panel = nil
        retriedScreen = false
        if model.content != nil { follow(bringToFront: true) }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.contentView = NSHostingView(rootView: HUDView(model: model))
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return panel
    }

    /// seconds を渡すと、その時間で消える。
    func show(_ content: HUDContent, seconds: Double? = nil) {
        hiding?.cancel()
        hiding = nil
        if content == .starting {
            // 前回の透明なビューや描画状態を次の録音に持ち越さない。
            panel?.orderOut(nil)
            panel = nil
            model.resetLevel()
            model.clearWords()
        }
        checkDisplay = content == .recording
        retriedScreen = false
        if content == .starting || content == .working { model.note = ""; model.silent = false; model.left = nil }
        model.content = content
        follow(bringToFront: true)
        if let seconds { hide(after: seconds) }
    }

    /// 表示時間が終わったら窓ごと片付ける。
    private func hide(after seconds: Double) {
        let work = DispatchWorkItem { [weak self] in
            self?.panel?.orderOut(nil)
            self?.panel = nil
            self?.retriedScreen = false
            self?.model.content = nil
            self?.model.clearWords()
        }
        hiding = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// 録音中の音量（0〜1）。
    func set(level: Double) { model.level = level }

    /// 話している途中の文字。1秒ごとにまとめて届くので、typeWords を続けて呼んで少しずつ見せる。
    func set(words: String) { model.words = words }
    func typeWords() { model.typeWords() }
    /// 波の下に添える一言（予約や、前の回の結果）。
    func set(note: String) { model.note = note }
    func set(silent: Bool) { if model.silent != silent { model.silent = silent } }
    func set(left: Int?) { if model.left != left { model.left = left } }
    func clearWords() { model.clearWords() }

    /// いま入力している画面へ動かす。
    func follow(bringToFront: Bool = false) {
        guard model.content != nil else { return }
        guard let area = Self.typingScreen()?.visibleFrame else {
            if !retriedScreen {
                retriedScreen = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.follow(bringToFront: true)
                }
            }
            return
        }
        retriedScreen = false
        if panel == nil { panel = makePanel() }
        guard let panel else { return }
        let origin = NSPoint(x: (area.midX - Self.size.width / 2).rounded(), y: area.minY)
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
        // 録音中は約0.5秒ごとに呼ばれる。窓が消えていたら表示を戻す。
        let visible = panel.isVisible && panel.occlusionState.contains(.visible)
        if !bringToFront && checkDisplay {
            checkDisplay = false
            let main = panel.screen == NSScreen.screens.first
            let active = panel.isOnActiveSpace
            timing.info("HUD visible=\(visible) primary=\(main) activeSpace=\(active)")
        }
        if bringToFront || !visible {
            panel.orderFrontRegardless()
        }
    }

    /// 前にあるアプリの、いちばん手前の窓がある画面。見るのは窓の位置だけ（題名や中身は読まない）。
    /// 窓が無ければ、マウスのある画面。
    static func typingScreen(of pid: pid_t? = NSWorkspace.shared.frontmostApplication?.processIdentifier) -> NSScreen? {
        let screens = NSScreen.screens
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        for window in list ?? [] where window[kCGWindowOwnerPID as String] as? pid_t == pid
            && window[kCGWindowLayer as String] as? Int == 0 {
            guard let raw = window[kCGWindowBounds as String] as? NSDictionary, let top = screens.first?.frame.maxY,
                  var rect = CGRect(dictionaryRepresentation: raw), rect.width > 100, rect.height > 50 else { continue }
            rect.origin.y = top - rect.maxY // 左上が原点の座標を、左下が原点の座標へ
            func shared(_ screen: NSScreen) -> CGFloat {
                let part = screen.frame.intersection(rect)
                return part.isNull ? 0 : part.width * part.height
            }
            if let best = screens.max(by: { shared($0) < shared($1) }), shared(best) > 0 { return best }
        }
        return screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
    }
}

@MainActor
final class HUDModel: ObservableObject {
    @Published var content: HUDContent?
    @Published private(set) var typed = "" // いま見せている、途中の文字
    @Published var note = ""
    @Published var silent = false // マイクから音が来ていない
    @Published var left: Int?     // 録音の残り秒数（少なくなってから）
    var words = ""
    var level = 0.0 // 波が毎コマ読みに来るので、変わっても画面全体は作り直さない
    private var shown = 0.0
    private var last = 0.0

    func clearWords() {
        words = ""
        typed = ""
    }

    func resetLevel() {
        level = 0
        shown = 0
        last = 0
    }

    /// 見せている文字を、届いた文字へ少しずつ近づける。聞き直しで変わった所は、そこから打ち直す。
    func typeWords() {
        guard typed != words else { return }
        let same = typed.commonPrefix(with: words)
        let rest = words.dropFirst(same.count)
        typed = same + rest.prefix(max(1, rest.count / 8))
    }

    /// 音量を、上がるときは速く、下がるときはゆっくり追いかけた値。
    func smoothLevel(at time: Double) -> Double {
        let step = min(max(time - last, 0), 0.1)
        last = time
        shown += (level - shown) * (1 - exp(-step / (level > shown ? 0.04 : 0.16)))
        return shown
    }
}

struct HUDView: View {
    @ObservedObject var model: HUDModel

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear
            if let content = model.content {
                card(content).transition(.identity)
            }
        }
        .padding(.bottom, 22)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: model.typed.isEmpty)
    }

    private func card(_ content: HUDContent) -> some View {
        inside(content)
            .foregroundStyle(Color(white: 0.12))
            .background(shape.fill(LinearGradient(colors: [.white, Color(white: 0.95)], startPoint: .top, endPoint: .bottom)))
            .overlay(shape.strokeBorder(.black.opacity(0.12), lineWidth: 1))
            .compositingGroup() // 影を中の文字に付けない
            .shadow(color: .black.opacity(0.28), radius: 9, y: 4)
            .fixedSize()
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 20, style: .continuous) } // 1行なら両端が丸い札

    @ViewBuilder private func inside(_ content: HUDContent) -> some View {
        switch content {
        case .starting, .recording, .working:
            VStack(spacing: 2) {
                HStack(spacing: 14) {
                    Wave(model: model, content: content)
                    if !model.typed.isEmpty { Words(text: model.typed).opacity(content == .working ? 0.55 : 1) }
                    if let left = model.left { small("残り \(left) 秒").monospacedDigit() }
                }
                if model.silent { small("音が入っていません").foregroundStyle(Color(red: 0.9, green: 0.4, blue: 0)) }
                if !model.note.isEmpty { small(model.note) }
            }.padding(.horizontal, 18).padding(.vertical, 7).frame(minHeight: 40)
        case .done:
            Image(systemName: "checkmark").font(.system(size: 17, weight: .bold))
                .foregroundStyle(Color(red: 0.07, green: 0.65, blue: 0.33)).frame(width: 40, height: 40)
        case .message(let text, let detail, let symbol):
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(symbol.hasPrefix("exclamation") ? Color(red: 0.9, green: 0.4, blue: 0) : Color(red: 0.2, green: 0.4, blue: 1))
                VStack(alignment: .leading, spacing: 2) {
                    Text(text).font(.system(size: 13, weight: .semibold))
                    if !detail.isEmpty { Text(detail).font(.system(size: 11.5)).foregroundStyle(Color(white: 0.4)) }
                }
            }.padding(.horizontal, 18).padding(.vertical, 9).frame(minHeight: 40)
        }
    }
}

private func small(_ text: String) -> Text {
    Text(text).font(.system(size: 11.5))
}

/// 話している途中の文字。横幅は変えず、長くなったら2行にして、古い行から上へ送る。
struct Words: View {
    let text: String
    private static let width = 420.0
    private static let font = NSFont.systemFont(ofSize: 14, weight: .medium)

    var body: some View {
        let long = (text as NSString).size(withAttributes: [.font: Self.font]).width > Self.width - 8
        Text(text).font(Font(Self.font)).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: Self.width, alignment: .leading)
            .frame(height: long ? 38 : 20, alignment: .bottom)
            .clipped()
    }
}

/// 波。準備中・録音中・文字にしている間で同じ棒を使い回し、色と動きだけを変える。
struct Wave: View {
    let model: HUDModel
    let content: HUDContent
    private static let count = 15

    private var colors: [Color] {
        switch content {
        case .recording: [Color(red: 1, green: 0.17, blue: 0.33), Color(red: 1, green: 0.42, blue: 0.2)]
        case .working: [Color(red: 0.15, green: 0.45, blue: 1), Color(red: 0.55, green: 0.32, blue: 1)]
        default: [Color(white: 0.7), Color(white: 0.7)]
        }
    }

    var body: some View {
        TimelineView(.animation(paused: content == .starting)) { time in
            Canvas { context, size in
                let t = time.date.timeIntervalSinceReferenceDate
                let level = model.smoothLevel(at: t)
                var bars = Path()
                for i in 0..<Self.count {
                    let height = 4 + 22 * swing(i, t, level)
                    bars.addRoundedRect(in: CGRect(x: Double(i) * 7, y: (size.height - height) / 2, width: 4, height: height),
                                        cornerSize: CGSize(width: 2, height: 2))
                }
                context.fill(bars, with: .linearGradient(Gradient(colors: colors), startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
            }
        }
        .frame(width: Double(Self.count) * 7 - 3, height: 26)
    }

    /// i 番目の棒の伸び（0〜1）。
    private func swing(_ i: Int, _ t: Double, _ level: Double) -> Double {
        let x = Double(i)
        switch content {
        case .recording: // 真ん中ほど大きく、棒ごとにずらして跳ねさせる。黙っていても少しだけ動く
            let center = cos((x / Double(Self.count - 1) - 0.5) * 2.4)
            let jump = 0.62 + 0.24 * sin(t * 11 + x * 2.1) + 0.14 * sin(t * 17 - x * 1.3)
            return min(max(center * (level * jump * 1.15 + 0.05 * (1 + sin(t * 4 + x * 0.7))), 0), 1)
        case .working: // 左から右へ流れる山
            return 0.55 * pow(max(sin(t * 7 - x * 0.45), 0), 2)
        default:
            return 0
        }
    }
}

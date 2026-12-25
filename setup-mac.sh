#!/usr/bin/env bash
#
# Mac に無料の音声入力を入れて、F5 で動くようにする。
# キー・録音・コピーは自作の Setsuna（mac-app/）、文字起こしは、自分で選んで置いたモデルを、箱の中のエンジンで動かす。
#
#     bash setup-mac.sh             # 入れる・設定し直す
#     bash setup-mac.sh --app       # Setsuna だけ作り直して入れる
#     bash setup-mac.sh --undo-key  # Setsuna を止め、F5 を元（Mac 標準の音声入力）に戻す
#
# 何度流してもよい。管理者権限は使わない。
set -euo pipefail

MODEL_FILE="Fun-ASR-MLT-Nano-2512-Q8_0.gguf"
MODEL_SHA="d12476d8d9f2baa0ebf738fa955fa05ed33a654f1567289033a810c45d9d9002"
MODEL="$HOME/Library/Application Support/Setsuna/models/$MODEL_FILE"
LABEL="local.voice-input-key"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

# F5 は「音声入力キー」（0x0c00cf）を出している。これを、ほかで使わない F18（0x07006d）に変える。
# F5 そのものにすると、ブラウザの再読み込みなどと重なるため。
HERE="$(cd "$(dirname "$0")" && pwd)"
APP="$HOME/Applications/Setsuna.app"
APP_LABEL="local.setsuna"
APP_PLIST="$HOME/Library/LaunchAgents/$APP_LABEL.plist"
SRC_KEY=0xC000000CF
DST_KEY=0x70000006D

check() { echo "$MODEL_SHA  $1" | shasum -a 256 -c - >/dev/null 2>&1; }

# モデルは自分で選んで置いてもらう（自動では取得しない）。確かめてある物は、中身も同じかを見る。
prepare_model() {
  local folder file found=""
  folder="$(dirname "$MODEL")"
  mkdir -p "$folder"
  for file in "$folder"/*.gguf; do
    if [ -L "$file" ]; then echo "  ${file##*/}: リンクは使えません。モデルのファイルそのものを置いてください" >&2; continue; fi
    [ -f "$file" ] || continue
    found=1
    if [ "$file" != "$MODEL" ]; then
      echo "  ${file##*/}: 確かめていないモデルです。入れたあと、メニューの「音声モデル」で選んでください"
    elif check "$file"; then
      echo "  ${file##*/}: 確かめてある物と同じです"
    else
      echo "  ${file##*/}: 中身が想定と違うので止めました。消してから、README の表のリンクでもう一度ダウンロードしてください（配布元の最新版は、中身が違います）" >&2; exit 1
    fi
  done
  [ -n "$found" ] || {
    echo "  モデルがありません。README の「モデルを選ぶ」を見て、.gguf のファイルをここに置いてください:" >&2
    echo "  $folder" >&2; exit 1
  }
}

TMP=""
trap '[ -z "$TMP" ] || rm -rf "$TMP"' EXIT
build_app() {
  TMP="$(mktemp -d)"
  bash "$HERE/mac-app/build.sh" "$TMP" >/dev/null
}

# 動いている Setsuna を止める。launchctl が止めるのは自動で起動した分だけなので、手で開いた分も止める
stop_app() {
  local running="^$APP/Contents/MacOS/Setsuna"
  launchctl bootout "gui/$(id -u)/$APP_LABEL" 2>/dev/null || true
  pkill -U "$(id -u)" -f "$running" || true
  for _ in 1 2 3 4 5; do
    pgrep -U "$(id -u)" -f "$running" >/dev/null || return 0
    sleep 1
  done
  echo "  Setsuna が終わりません。メニューの「終了」で終えてから、もう一度流してください" >&2; return 1
}

# LaunchAgent を登録する。直前の bootout が片づくまで登録できないことがあるので、少し待って試し直す
register() {
  for _ in 1 2 3 4 5; do
    launchctl bootstrap "gui/$(id -u)" "$1" 2>/dev/null && return 0
    sleep 1
  done
  return 1
}

# build_app で作った物に入れ替える
install_app() {
  mkdir -p "$(dirname "$APP")" "$(dirname "$APP_PLIST")"
  stop_app
  rm -rf "$APP"
  mv "$TMP/Setsuna.app" "$APP"
  cat > "$APP_PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$APP_LABEL</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/Setsuna</string></array>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST_EOF
  plutil -lint -s "$APP_PLIST"
  register "$APP_PLIST" && return 0
  echo "  Setsuna を起動できませんでした。もう一度流すか、やめるなら --undo-key を付けて流してください" >&2; return 1
}

# hidutil の今の割り当て（--get の出力を標準入力で受ける）から、自分の分以外を --set 用の JSON にする。
# 自分の分は、元のキーと行き先の両方が同じ物だけ。同じキーを別の物に変えている人の設定は残す。
# 出力はキーボードなどの機器ごとに並ぶので、まとめて重複を除く。読み取れない形なら失敗する（知らない割り当てを消さないため）。
other_keys() {
  python3 -I -c '
import json, re, sys
text = re.sub(r"(?m)^RegistryID\s+Key\s+Value\s*$|^[0-9a-f]+\s+UserKeyMapping\b|\(null\)", "", sys.stdin.read())
if re.sub(r"\{[^{}]*\}|[\s(),]", "", text):
    sys.exit("キー割り当てを読み取れません")
names = ("HIDKeyboardModifierMappingSrc", "HIDKeyboardModifierMappingDst")
mine, keys = dict(zip(names, (int(value, 16) for value in sys.argv[1:]))), []
for block in re.findall(r"\{([^{}]*)\}", text):
    pairs = dict(re.findall(r"(\w+)\s*=\s*(\d+);", block))
    if set(pairs) != set(names):
        sys.exit("キー割り当てを読み取れません")
    key = {name: int(value) for name, value in pairs.items()}
    if key != mine and key not in keys:
        keys.append(key)
print(json.dumps({"UserKeyMapping": keys}, separators=(",", ":")))
' "$SRC_KEY" "$DST_KEY"
}

# 動かない Mac では、取得や組み立てを始める前に止める
need_mac() {
  local version; version="$(sw_vers -productVersion)"
  [ "$(uname -m)" = arm64 ] || { echo "Apple シリコンの Mac が要ります（Rosetta で開いたターミナルでも動きません）" >&2; exit 1; }
  [ "${version%%.*}" -ge 26 ] || { echo "macOS 26 以上が要ります（この Mac は $version）" >&2; exit 1; }
  xcode-select -p >/dev/null 2>&1 || { echo "Xcode のコマンドラインツールが要ります。xcode-select --install を流して、入れ終わってからもう一度流してください" >&2; exit 1; }
}

# ログイン時の LaunchAgent は自分の1件だけを設定し直すので、ほかの割り当てがあると消してしまう。その場合は何もしない
need_free_keys() {
  local others; others="$(hidutil property --get UserKeyMapping | other_keys)"
  [ "$others" != '{"UserKeyMapping":[]}' ] || return 0
  echo "  別のキー割り当てがあるので、F5 は変えずに止めました（hidutil property --get UserKeyMapping で確認）" >&2
  echo "  今の割り当てのまま使うには、代わりに bash \"$HERE/setup-mac.sh\" --app を流し、メニューの「話すキー」で F5 以外を選んでください" >&2
  exit 1
}

if [ "${1:-}" = "--app" ]; then
  need_mac
  prepare_model
  build_app
  install_app
  echo "Setsuna を入れました（開発用の証明書が無い Mac では、作り直すたびに許可を聞かれます）。"
  exit 0
fi
if [ "${1:-}" = "--undo-key" ]; then
  # F5 を変えていなければ（--app だけで入れた人）、キー割り当てには触らない。変えてあれば、残す分を先に読む
  rest=""
  if [ -f "$PLIST" ]; then rest="$(hidutil property --get UserKeyMapping | other_keys)"; fi
  stop_app
  rm -f "$APP_PLIST"
  if [ -n "$rest" ]; then
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    hidutil property --set "$rest" >/dev/null
    rm -f "$PLIST" # 途中で失敗しても、もう一度流せば続きができるように最後に消す
    echo "F5 を Mac 標準の動きに戻しました。"
  fi
  tmp_dir="$(getconf DARWIN_USER_TEMP_DIR)"
  rm -rf "${tmp_dir%/}/local.setsuna" # 録音の一時フォルダ
  echo "Setsuna を止めました。"
  echo "もう使わないなら、システム設定の「プライバシーとセキュリティ」で Setsuna の許可をオフにし、"
  echo "~/Applications/Setsuna.app をゴミ箱へ入れてください（許可だけ残さないため）。"
  echo "モデル・単語・記録も消すなら、~/Library/Application Support/Setsuna も消します。"
  exit 0
fi
[ $# -eq 0 ] || { echo "使えるのは --app と --undo-key だけです: $*" >&2; exit 2; }
need_mac
need_free_keys # 時間のかかる取得と組み立ての前に見る

echo "1/4 モデルを確かめる"
prepare_model

echo "2/4 Setsuna を組み立てる（初回は数分かかります）"
build_app

need_free_keys # 組み立てている間に足されていないか、もう一度見る

echo "3/4 Setsuna を入れ替える"
install_app

echo "4/4 F5 の割り当て"
MAP="{\"UserKeyMapping\":[{\"HIDKeyboardModifierMappingSrc\":$SRC_KEY,\"HIDKeyboardModifierMappingDst\":$DST_KEY}]}"
mkdir -p "$(dirname "$PLIST")"
cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>/usr/bin/hidutil</string><string>property</string><string>--set</string><string>$MAP</string>
  </array>
  <key>RunAtLoad</key><true/>
</dict></plist>
PLIST_EOF
plutil -lint -s "$PLIST"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
register "$PLIST" || { echo "  F5 の割り当てを登録できませんでした。もう一度流してください" >&2; exit 1; }
cat <<'MSG'

入りました。あとは本人の操作だけです。
  1. F5 を1回押して、Setsuna の「マイク」を許可する
  2. もう一度 F5 を押して話す（長押し＝離すと終了／短く押す＝もう一度押すと終了）
  3. 音が鳴ったら、カーソルの所に文字が入る
自動で貼るには、もう1つ許可が要ります。メニューバーのマイクの印 →「自動で貼る（許可を出す…）」を押し、
開いた設定（システムとアプリの保護の上書き／アクセシビリティ）で Setsuna をオンにします。
オンにしなければ、文字はコピーされるだけなので ⌘V で貼ります。
Setsuna は、ログインすると自動で起動します。やめるときは --undo-key を付けて流してください。
MSG

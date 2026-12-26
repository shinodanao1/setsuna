#!/usr/bin/env bash
# Setsuna.app を作る。使い方: bash build.sh [出力先フォルダ]（省略すると一時フォルダ）
# 文字起こしエンジンは transcribe.cpp（コミット固定）から静的に組み立て、出来た物はキャッシュで使い回す。
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:-$(mktemp -d)}"
APP="$OUT/Setsuna.app"

ENGINE_REPO="https://github.com/handy-computer/transcribe.cpp"
ENGINE_COMMIT="fcdf11ce393741db1bf7a84c9d3b6d74c6684866" # v0.6.0
CMAKE_REQ="cmake==4.5.1 --hash=sha256:0186dbbe478778bf84be5285ae3ed7efdf16cd7956aa10b150b52d3d3846c853"
TARGET="$(uname -m)-apple-macos26.0"
CACHE="$HOME/Library/Caches/local.setsuna.build"
ENTRY="$CACHE/$ENGINE_COMMIT-$TARGET-$(cat "$SRC/engine.c" "$SRC/engine-Info.plist" "$SRC/build.sh" | shasum -a 256 | cut -c1-16)"

WORK=""
trap '[ -z "$WORK" ] || rm -rf "$WORK"' EXIT

# ライセンスの全文を、組み込むソースから写して1つにまとめる
licenses() {
  local s="$1" f
  echo "Setsuna の文字起こしエンジンに組み込まれている第三者のコードと、使うモデルのライセンス。"
  for f in LICENSE ggml/LICENSE src/third_party/miniz/LICENSE src/third_party/silero_vad/LICENSE; do
    printf '\n===== transcribe.cpp %s: %s =====\n\n' "${ENGINE_COMMIT:0:7}" "$f"
    cat "$s/$f"
  done
  printf '\n===== ggml/src/ggml-cpu/llamafile/sgemm.cpp（llamafile） =====\n\n'
  awk '!/^\/\//{exit} {print}' "$s/ggml/src/ggml-cpu/llamafile/sgemm.cpp"
  printf '\n===== YaRN（ggml の rope に含まれる。MIT License。許諾条文は上の MIT と同じ） =====\n\n'
  grep -A1 'YaRN algorithm based on' "$s/ggml/src/ggml-cpu/ops.cpp"
  printf '\n===== Sleef（対数の計算を移植した部分） =====\n\n'
  grep -A1 'Sleef is Copyright' "$s/src/arch/nemotron3_diar/torch_logf.h"
  printf '\n===== Arm Optimized Routines（指数の計算を移植した部分。MIT License。許諾条文は上の MIT と同じ） =====\n\n'
  echo 'Copyright (c) 1999-2022, Arm Limited. (https://github.com/ARM-software/optimized-routines)'
  printf '\n===== llama.cpp（Unicode の表を含む。MIT License） =====\n\n'
  awk '!/^\/\//{exit} {print} /upstream file is in turn|Database by llama.cpp/{n++} n==2{exit}' "$s/src/transcribe-unicode-data.cpp"
  cat <<'MODEL'

===== モデル（このアプリには含めず、別に取得する） =====

Fun-ASR-Nano (Fun-ASR-MLT-Nano-2512)
  作者: FunAudioLLM / Alibaba
  ライセンス: 変換版の表示は FunASR Model Open Source License Agreement v1.1 (https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE)
              元のモデルの Hugging Face での表示は Apache-2.0 で、食い違っている
  GGUF への変換: handy-computer (https://huggingface.co/handy-computer/Fun-ASR-MLT-Nano-2512-gguf)
MODEL
}

build_engine() {
  mkdir -p "$CACHE"
  WORK="$(mktemp -d "$CACHE/work.XXXXXX")" # キャッシュと同じ場所に作り、完成してから mv で置く
  local src="$WORK/src" cmake jobs
  git init -q "$src"
  git -C "$src" fetch -q --depth 1 "$ENGINE_REPO" "$ENGINE_COMMIT"
  git -C "$src" checkout -q FETCH_HEAD
  [ "$(git -C "$src" rev-parse HEAD)" = "$ENGINE_COMMIT" ] || { echo "エンジンのソースのコミットが違います" >&2; exit 1; }
  if ! cmake="$(command -v cmake)"; then # 無ければ一時的に入れて使い、あとで消す
    python3 -m venv "$WORK/venv"
    echo "$CMAKE_REQ" > "$WORK/requirements.txt"
    "$WORK/venv/bin/pip" install -q --no-cache-dir --disable-pip-version-check \
      --require-hashes --only-binary=:all: -r "$WORK/requirements.txt"
    cmake="$WORK/venv/bin/cmake"
  fi
  jobs="$(sysctl -n hw.ncpu)"
  [ "$jobs" -le 6 ] || jobs=6
  "$cmake" -S "$src" -B "$WORK/build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 \
    -DTRANSCRIBE_BUILD_SHARED=OFF -DTRANSCRIBE_BUILD_TESTS=OFF -DTRANSCRIBE_BUILD_EXAMPLES=OFF -DGGML_RPC=OFF \
    -DGGML_CCACHE=OFF -DCMAKE_C_FLAGS=-w -DCMAKE_CXX_FLAGS=-w # 他人のコードの警告は出さない
  "$cmake" --build "$WORK/build" -j "$jobs"
  "$cmake" --install "$WORK/build" --prefix "$WORK/prefix"

  local lib="$WORK/prefix/lib"
  mkdir "$WORK/entry"
  clang -std=c11 -O2 -Wall -Wextra -target "$TARGET" -I "$WORK/prefix/include" -c "$SRC/engine.c" -o "$WORK/engine.o"
  # Info.plist を埋め込むのは、GPU の作り置きの置き場所（CACHE）の名前をそろえるため
  clang -target "$TARGET" "$WORK/engine.o" \
    "$lib/libtranscribe.a" "$lib/libggml.a" "$lib/libggml-cpu.a" "$lib/libggml-metal.a" "$lib/libggml-base.a" \
    -lc++ -framework Accelerate -framework Foundation -framework Metal -framework MetalKit \
    -Wl,-sectcreate,__TEXT,__info_plist,"$SRC/engine-Info.plist" -o "$WORK/entry/setsuna-engine"
  licenses "$src" > "$WORK/entry/THIRD-PARTY-LICENSES.txt"
  [ -d "$ENTRY" ] || mv "$WORK/entry" "$ENTRY"
  rm -rf "$WORK"
  WORK=""
}

[ -d "$ENTRY" ] || build_engine >&2

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -parse-as-library -target "$TARGET" "$SRC"/*.swift -o "$APP/Contents/MacOS/Setsuna"
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"
cp "$SRC/engine.sb" "$APP/Contents/Resources/engine.sb"
cp "$ENTRY/THIRD-PARTY-LICENSES.txt" "$APP/Contents/Resources/"
cp "$ENTRY/setsuna-engine" "$APP/Contents/MacOS/setsuna-engine"
codesign --force --sign - --identifier local.setsuna.engine "$APP/Contents/MacOS/setsuna-engine"
# 許可は署名に結び付く。自分の開発用の証明書があればそれで署名し、作り直しても許可が外れないようにする。
# 無ければ仮の署名（作り直すたびに許可を聞かれる）。runtime は、許可を持つアプリに他のコードを差し込ませないため。
ID="$(security find-identity -v -p codesigning | awk '/"Apple Development: /{print $2; exit}')"
codesign --force --sign "${ID:--}" --options runtime --timestamp=none --entitlements "$SRC/Setsuna.entitlements" "$APP"
codesign --verify --strict "$APP"
echo "$APP"

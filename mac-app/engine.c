// setsuna-engine: 標準入力の音声（16kHz モノラル float32 の生データ）を文字にして標準出力へ出す。
// ファイルに触るのはモデルを読むときだけ。通信・録音・クリップボードの機能は持たない。
// Fun-ASR は長い音声を分けて処理しない（120 秒で後半が欠け、300 秒で崩れた）ので、静かな所で区切って渡す。
//     setsuna-engine <model.gguf> [単語...]  < pcm    終了コード: 0 成功 / 3 一部を飛ばした / ほか 失敗
//     setsuna-engine --warmup <model.gguf>            GPU の作り置きを作るだけ
#include "transcribe.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHUNK_SECONDS 30 // 合成音声832文字の誤り: 20秒 111・30秒 95・45秒 109・60秒 116（2回の合計）
enum {
    RATE = 16000,
    MAX_SAMPLES = RATE * 330,     // Setsuna の録音の上限（5分）より少し長く
    CHUNK = RATE * CHUNK_SECONDS, // 1回に渡す長さの上限
    SHORTEST = RATE * 5,          // 区切ったあとの長さの下限
    MIN_PAUSE_CHUNK = RATE * 8,   // 息継ぎで先行処理を始める最小の長さ（文脈を保つ）
    PAUSE_STEPS = 5,              // 息継ぎとみなす無音の長さ（0.5 秒）
    STEP = RATE / 10,             // 音量を測る幅（0.1 秒）
    MAX_PARTS = 128,              // 区切りの数の上限（5秒ずつでも66個）
};
static const float SILENCE = 0.002f * 0.002f; // Main.swift の silenceRMS と同じ（2乗で比べる）

static float power(const float * pcm, size_t n) {
    float sum = 0;
    for (size_t i = 0; i < n; i++) sum += pcm[i] * pcm[i];
    return n ? sum / (float) n : 0;
}

// from〜to の間でいちばん静かな所（0.3 秒の幅）の真ん中。
static size_t quietest(const float * pcm, size_t from, size_t to) {
    size_t best = to;
    float lowest = INFINITY;
    for (size_t i = from; i + 3 * STEP <= to; i += STEP) {
        float p = power(pcm + i, 3 * STEP);
        if (p < lowest) { lowest = p; best = i + 3 * STEP / 2; }
    }
    return best;
}

// 次に渡す長さ。上限より長ければ、後ろ半分の静かな所で切る。
// 残りが短くなりすぎる所では切らない（雑音だけの短い区間は、同じ語の繰り返しになって失敗する）。
static size_t next_chunk(const float * pcm, size_t n) {
    if (n <= CHUNK) return n;
    return quietest(pcm, CHUNK / 2, n - SHORTEST < CHUNK ? n - SHORTEST : CHUNK);
}

// width ごとに測った音量のうち、いちばん大きいもの。
static float loudest(const float * pcm, size_t n, size_t width) {
    float top = 0;
    for (size_t i = 0; i < n; i += width) top = fmaxf(top, power(pcm + i, n - i < width ? n - i : width));
    return top;
}

// 十分な長さの声のあとに息継ぎ（0.5 秒の無音）が来たら、語尾の余白を残して先行処理の区切りを返す。
static size_t pause_cut(const float * pcm, size_t n) {
    if (n < MIN_PAUSE_CHUNK || n > CHUNK) return 0;
    float top = loudest(pcm, n, RATE / 2);
    if (top < SILENCE) return 0;
    float rel = fminf(top / 100.0f, SILENCE * 16.0f);
    float thresh = fmaxf(SILENCE, rel);
    for (size_t i = 0; i < PAUSE_STEPS; i++) {
        if (power(pcm + n - (i + 1) * STEP, STEP) >= thresh) return 0;
    }
    return n - (PAUSE_STEPS - 2) * STEP;
}

// 文字にできた区間。声に比べて小さすぎる区間は、全部聞き終えてから落とす（あとから大きな声が来ることがある）。
static struct part { char * text; float loud; } parts[MAX_PARTS];
static int n_parts, skipped;

// 1区間を文字にして parts に足す。繰り返しになったら、半分ほどに切ってやり直す。
// それでもだめな区間は飛ばして、skipped に数える。
static void run(struct transcribe_session * session, const struct transcribe_run_params * params,
                const float * pcm, size_t n) {
    if (loudest(pcm, n, STEP) < SILENCE) return;
    transcribe_status st = transcribe_run(session, pcm, (int) n, params);
    if (st == TRANSCRIBE_OK) {
        const char * full = transcribe_full_text(session);
        if (full == NULL) _Exit(1);
        char * text = strdup(full);
        if (text == NULL || n_parts == MAX_PARTS) _Exit(1);
        parts[n_parts++] = (struct part) { text, loudest(pcm, n, RATE / 2) };
    } else if (st != TRANSCRIBE_ERR_OUTPUT_REPETITION) {
        fprintf(stderr, "run: %s\n", transcribe_status_string(st));
        _Exit(1);
    } else if (n >= 3 * SHORTEST) {
        size_t cut = quietest(pcm, SHORTEST, n - SHORTEST);
        run(session, params, pcm, cut);
        run(session, params, pcm + cut, n - cut);
    } else {
        ++skipped;
    }
}

int main(int argc, char ** argv) {
    int warmup = argc == 3 && strcmp(argv[1], "--warmup") == 0;
    if (warmup) { argv++; argc--; }
    if (argc < 2) { fprintf(stderr, "usage: %s [--warmup] model.gguf [word...] < pcm\n", argv[0]); return 2; }
    // 先にモデルを開いて待つ（録音の始まりと同時に起動されるので、話している間に読み込みが終わる）
    struct transcribe_session * session = NULL;
    transcribe_status st = transcribe_open(argv[1], NULL, NULL, &session);
    if (st != TRANSCRIBE_OK) { fprintf(stderr, "open: %s\n", transcribe_status_string(st)); _Exit(1); }

    float * pcm = malloc((size_t) (warmup ? 2 * RATE : MAX_SAMPLES) * sizeof(float));
    if (pcm == NULL) _Exit(1);
    struct transcribe_run_params params;
    transcribe_run_params_init(&params);
    // モデルが日本語の指定を受け付けなければ、付けない（一覧を持たないモデルは、何を渡しても通る）
    const struct transcribe_model * model = transcribe_get_model(session);
    struct transcribe_capabilities caps;
    transcribe_capabilities_init(&caps);
    params.language = "ja";
    if (transcribe_model_get_capabilities(model, &caps) == TRANSCRIBE_OK && caps.n_languages > 0) {
        params.language = NULL;
        for (int i = 0; i < caps.n_languages; i++) {
            if (strcmp(caps.languages[i], "ja") == 0) params.language = "ja";
        }
    }
    if (warmup) { // GPU の作り置きを作るだけ。結果は使わない
        memset(pcm, 0, 2 * RATE * sizeof(float));
        for (int seconds = 1; seconds <= 2; seconds++) { // 1.2 秒あたりを境に、使う部品が変わる
            st = transcribe_run(session, pcm, seconds * RATE, &params);
            // 無音が繰り返しや長すぎる出力になるのは、動いている。ほかの失敗は、起動の知らせに出す
            if (st != TRANSCRIBE_OK && st != TRANSCRIBE_ERR_OUTPUT_REPETITION && st != TRANSCRIBE_ERR_OUTPUT_TRUNCATED) {
                fprintf(stderr, "warmup: %s\n", transcribe_status_string(st));
                _Exit(1);
            }
        }
        _Exit(0);
    }

    if (transcribe_model_supports(model, TRANSCRIBE_FEATURE_VOCABULARY)) { // 単語の手がかりも、受け付けるときだけ
        params.vocabulary   = (const char * const *) (argv + 2);
        params.n_vocabulary = argc - 2;
    }
    // 話している間に届いた分から文字にしていく。息継ぎか次の区切りが決まるだけ届けば、続きを待たない
    size_t n = 0, at = 0;
    for (int more = 1; more || at < n;) {
        size_t len = 0;
        while (more && n - at < CHUNK + SHORTEST) {
            size_t want = MAX_SAMPLES - n < STEP ? MAX_SAMPLES - n : STEP;
            size_t got = fread(pcm + n, sizeof(float), want, stdin);
            n += got;
            more = got == want && n < MAX_SAMPLES;
            if ((len = pause_cut(pcm + at, n - at)) > 0) break;
        }
        if (len == 0) len = next_chunk(pcm + at, n - at);
        if (len > 0) run(session, &params, pcm + at, len);
        at += len;
    }
    if (n == MAX_SAMPLES && getchar() != EOF) skipped++; // 長すぎる音声の残りは読まない。黙って捨てず、一部だと知らせる
    if (n == 0 || ferror(stdin)) { fprintf(stderr, "no audio\n"); _Exit(1); }

    float floor = loudest(pcm, n, RATE / 2) / 100; // いちばん大きい 0.5 秒より 20 dB 小さい
    for (int i = 0; i < n_parts; i++) {
        if (parts[i].loud < floor) { skipped++; continue; }
        fputs(parts[i].text, stdout);
    }
    putchar('\n');
    if (fflush(stdout) != 0) _Exit(1);
    // 3 は飛ばした所があるとき（全部飛ばして文が空のときも。雑音だけの録音がこうなる）。1 は動かなかったときだけ
    _Exit(skipped ? 3 : 0); // 片づけは OS に任せる（終わりを速くする）
}

# Gemini self-test (2026-12-12)

Tool: `Pip --gemini-selftest` with the user's own free-tier key (`selftest-runs.log` in the task folder has the raw lines).
Times are from sending the request; each request has a 45 s cap and a 4 s pause before it.

## Models

| model | streamed requests ok | first text | notes |
|---|---|---|---|
| gemini-3.8-flash (run 15:43) | 4 of 9 streamed (a, d1 x2, d3 candidate), probe ok | 28-43 s | 4 timeouts at 45 s (b, d2 x2, d3 default); (c) image got HTTP 503 |
| gemini-3.5-flash-lite (run 15:53) | 9 of 9 streamed, probe ok (10 of 10) | 0.3-0.7 s (image 1.45 s) | all answers good |

Counts are streamed requests (a, b, c, d1-d3 x2 = 9) plus the raw probe.

### Latency, gemini-3.5-flash-lite (ms)

| request | first text | total | chars |
|---|---|---|---|
| a "Reply with the word ok." | 443 | 446 | 2 |
| b Pip prompt + history, Indonesian | 299 | 355 | 44 |
| c synthetic image | 1450 | 1456 | 11 |
| d1 default / low | 377 / 431 | 1861 / 1396 | 1939 / 1311 |
| d2 default / low | 739 / 457 | 2249 / 2407 | 1844 / 2003 |
| d3 default / low | 471 / 484 | 2134 / 2177 | 1020 / 928 |

### Latency, gemini-3.8-flash (ms)

| request | first text | total |
|---|---|---|
| a | 28253 | 28261 |
| b | timeout | 45000 |
| c | HTTP 503 | 1551 |
| d1 default / low | 41471 / 43121 | 44478 / 45857 |
| d2 default / low | timeout / timeout | 45000 / 45000 |
| d3 default / low | timeout / 28367 | 45000 / 34962 |

The 3.8-flash probe reported thoughtsTokenCount 107 for a one-word answer, consistent with thinking dominating the latency.

## Confirmed request format

- Header `x-goog-api-key` (HTTP 200; key accepted).
- URL `/v1beta/models/<model>:streamGenerateContent?alt=sse`.
- `systemInstruction`: works (b answered short, in Indonesian, as Pip's prompt asks).
- Roles `user` / `model`: accepted (history in b).
- Image as `inlineData` with `image/jpeg`: works (c read "PIP TEST 42").
- `generationConfig.maxOutputTokens`: accepted; the cap was not hit.
- `generationConfig.thinkingConfig.thinkingLevel` = "low": accepted on both models (no 400).
- First SSE event top-level keys: candidates, modelVersion, responseId, usageMetadata.
- Quota (429) error shape: not observed. `GeminiFailure.from` is unchanged.

## Decisions

- Model: default `gemini-3.5-flash-lite`. Reason: first text 0.3-0.7 s against 28-43 s with timeouts on 3.8-flash, and the docs call it the fastest, low-latency model, free on the Free tier.
- Thinking: send no thinking field (`GeminiProtocol.defaultThinking = nil`). The model default (minimal on flash-lite) and "low" gave comparable answers and latency, so there is nothing to gain from "low". "minimal" would error on 3.8-flash if the model is changed.

## Answers to the how-to questions (gemini-3.5-flash-lite, as logged, truncated)

- d1 default: "Splitting a clip in CapCut is one of the most basic and frequently used editing skills. Here is how to do it on both mobile and desktop (PC/Mac). ... Method 1: On Mobile (iPhone & Android) 1. Open your project in CapCut. 2. Tap on the video clip on the timeline ..."
- d1 low: "Splitting a clip in CapCut is quick and easy. Here is how to do it on both mobile and desktop: ### On Mobile (iPhone & Android) 1. Open your project in CapCut. ... 4. Tap the **Split** tool in the toolbar ..."
- d2 default: "Menambahkan teks di DaVinci Resolve sangat mudah. Anda bisa melakukannya menggunakan panel **Effects Library**. ... Langkah 1: Buka Halaman Edit ..."
- d2 low: "Menambahkan teks di DaVinci Resolve sangatlah mudah. Anda bisa menggunakan teks biasa atau teks Animasi (Fusion Titles) ... Cara 1: Menggunakan "Text" Standar ..."
- d3 default: "Adobe Premiere Proでクリップを速く(早送り)する方法はいくつかありますが、最も簡単でよく使われる「速度・デュレーション」の変更と、「レート調整ツール」の2つの方法をご紹介します。..."
- d3 low: "Premiere Proでクリップを速く(早送り)する方法はいくつかありますが、最も簡単でよく使われる「速度・デュレーション」の変更方法を解説します。..."

## Facts from Google's docs (read 12/12, under https://aistudio.google.com/)

- `docs/thinking.md`, `docs/models/gemini-3.8-flash.md`: 3.8-flash supports thinking levels low/medium/high, default medium; "minimal" returns an error.
- `docs/models/gemini-3.5-flash-lite.md`: supports minimal/low/medium/high, default minimal; described as the "fastest" and "low-latency" model; free of charge on the Free tier.
- `docs/models.md`: recommends "Gemini 4 Hydrogen or 3.5 Flash-Lite" for new projects.
- `docs/optimization.md`: Standard tier latency is "Seconds to minutes".
- `docs/rate-limits.md`: free-tier per-model limits are shown only in AI Studio; the daily limit resets at midnight Pacific.
- `docs/api-errors.md`: 503 means "temporarily overloaded or down".

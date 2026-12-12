# M5 measurements: local model speed (2026-12-12)

Machine: MacBook Air M1, 8 GB RAM, macOS 27.2.1. Ollama 0.40.21. Swap 5.8–9.5 GB in use during the runs
(Pip with whisper loaded, Claude app, browser). Tool: `pipctl ask`. Times are from sending the request.
"New image" = a picture Ollama hasn't seen (its prompt cache only helps for an identical prefix).

## Text only (no screenshot)

| model | language | first token | notes |
|---|---|---|---|
| 4b | English | 12 673 ms | cold: 11 070 ms model load |
| 4b | Indonesian | 725 ms | warm |
| 4b | Japanese | 897 ms | warm |

## One new 1024 px image

| model | num_ctx | GPU placement (`ollama ps`) | first token (3 runs) |
|---|---|---|---|
| qwen3-vl:4b-instruct | 8192 | 30% CPU / 70% GPU, 4.2 GB | 22 527, 20 431, 19 185 ms |
| qwen3-vl:4b-instruct | 4096 | 24% CPU / 76% GPU, 3.9 GB | 14 568, 13 473 ms (+ a cold 20 966) |
| qwen3-vl:2b-instruct | 8192 | 100% GPU, 2.3 GB | 6 416, 6 449 ms (+ a cold 11 163) |

- A 1024 px, 768 px and 512 px image all cost **1 134 prompt tokens**: Ollama resizes images itself, so
  downscaling below 1024 px saves nothing on the model side.
- The 4b model doesn't fit in the GPU's share of memory on this 8 GB Mac, which is why it's 2–3× slower.

## Speed-trick experiment (plan Task 5 step 6)

Prewarm = send the system prompt + screenshot (empty question, `num_predict` 1) first, then the real
request with the same prefix. Placement `.afterImage` (language only at the end of the user message,
since the language isn't known at key press). Model 2b. Images rotated so each run is new (rotation
enlarges the canvas, so token counts are 1 259–2 128, higher than a real screenshot).

| | first token, 3 runs | prewarm itself |
|---|---|---|
| afterImage, no prewarm | 7 710, 10 488, 14 020 ms | – |
| afterImage, prewarm | **216, 218, 195 ms** | 15 406, 13 543, 8 233 ms |

The `.system` + prewarm combination wasn't run: in the app the language is unknown at key press, so a
`.system` prefix can't be prepared in advance.

**Decision (plan rule: adopt if median first token drops ≥ 1 000 ms): adopt `.afterImage` + prewarm at
key press.** Median first token 10 488 → 216 ms once the prewarm has finished. The image work still
happens; it now overlaps with the user speaking and with speech-to-text, so what remains after key
release is whatever of the prewarm hasn't finished by then.

## Consequence for the 5 s target

Speech-to-text alone is ~2.8 s. With the 4b model a new screenshot needs 13–22 s, more than a question
takes to ask, so it can't meet the target. The 2b model (~6 s per image, overlapped with speaking) is the
only configuration measured here that might. To be confirmed end to end in M7/M10.

## Voice delay on the user's Mac (2026-12-12)

The user said the voice "sounds late". Log of their test: speech-to-text 8.8 s (normally 2.8 s), first word
7.1 s (normally 0.7 s). Cause: memory. 9% free, 6.7 GB swapped; `top` showed llama-server's 2.65 GB almost all
compressed, so both models had to be brought back from swap after sitting idle.

Fixes:
- Wake both models at key press (whisper: encoder pass on 1 s of silence, ~0.75 s; Ollama: 1-token request with
  the same system prompt, 0.4–2.2 s), overlapping the user's talking.
- The first spoken piece may end at a clause mark (≥24 chars, ≥10 for CJK), so speech starts sooner.

`--replay` of the user's 1.9 s English clip, 5 runs, release → first audio: 6121, 3910, 4291, 5591, 3870 ms
(3 of 5 under 5 s). Speech-to-text is now the biggest piece (~3.0 s).

Tried and rejected: whisper audio_ctx 512 for clips under 10 s. Transcription 0.7 s instead of 2.2 s, but it
changed the user's real transcripts ("12x7" → "I shall do a blessed kind of two"; "What's on my screen now?" →
"It's on my screen now."). Full window kept.

## M4 on the user's Mac: screenshot cost (2026-12-12)

Capture verified: 1024×640 JPEG of the display under the cursor, matches the screen, Pip's bubble excluded.
In-app timings (9% memory free): capture 2.0–4.3 s; model prewarm with the new image 10.4–13.1 s (M5: ~6.4 s);
"1 tambah 1 berapa?" with screen = 12.2 s release → first audio (text-only run just before: 4.7 s).
Cancelling the image request does not stop Ollama: a text question sent after cancelling waited 8.3 s
(1.3 s alone), and the "cancelled" image was then served from cache in 0.26 s.

## Screen only when needed (user's choice, 2026-12-12)

ScreenRouter: a screen word (screen/layar/画面…) sends the screenshot at once; otherwise a one-word yes/no
question to the model, text only, ~0.15 s. First prompt (examples inside the instructions): the 2b model said
yes to all 31 test questions or answered them ("Tokyo", "84"), 14 wrong. With the examples as earlier chat
turns and the question quoted: 31/31 on the tuning set, 23/24 on unseen questions (en/id/ja). The one miss
(富士山の高さは?) went the safe way (screen sent when not needed). Unclear replies count as yes.

Replays after this change ran with swap at 7.1 of 8 GB (thrashing): plain questions 8.2–13.4 s release → first
audio, text-only warm-up 3.4–5 s (normally 0.4 s). Not used for tuning. Screen Recording had been reset by the
rebuild (ad-hoc signing), so the screen path wasn't exercised in these runs.

## Router gate and misheard hint (2026-12-12, evening)

The user's "Can you write a docs?" and "Maybe like a poster design" got "I didn't catch it": the always-on
"may be misheard" sentence in the system prompt made the 2b model refuse clear questions. Whisper's mean token
probability on the user's clips does not separate misheard from clear well (clear 0.54–0.97, garbled 0.48–0.84),
so the hint is now per turn and only below 0.5 (the garbled "satu tomu satu raba" was 0.48).

The model router said "yes" to writing/design requests (docs, poster: 6 of 32 wrong, all yes). Gate: without a
pointing or app word (this, here, ini, sini, この, button, tombol, ボタン…) the answer is "no" without asking the
model. Tuning set 32/32 (20 decided by the gate). Unseen set 23/24; the miss, "Explain the chart on the left",
went the cheap way (no screen).

Replay of five of the user's clips in a row, with session memory: follow-up "Maybe like a poster design" answered
in context; "write me a docs" answered; screen question without permission shows how to turn it on; garbled clip
gets "please say it again".

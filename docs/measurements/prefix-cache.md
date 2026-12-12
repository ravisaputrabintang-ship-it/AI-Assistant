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

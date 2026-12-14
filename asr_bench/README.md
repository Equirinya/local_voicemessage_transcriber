# ASR test bench

Compares on-device speech recognition models on your own voice messages.
It uses **sherpa-onnx 2.0.4 (Python)**, the same engine as the `sherpa_onnx` Flutter package.
Two extra models (`cohere2_full`, `gigaam_multi`) run through **transcribe.cpp 0.6.0** (Python binding, CPU only), the engine behind the `transcribe_cpp` Flutter package.
The model files are the same ones the app would download, and the VAD and streaming settings match `lib/transcribe.dart`.
So the results carry over directly to the app.

## Usage

```bash
cd asr_bench
uv run bench.py list                 # candidates + which are downloaded
uv run bench.py download             # all (~8.3 GB), or: download parakeet_v3 cohere2_nano
# put voice messages in audio/  (ogg/opus/m4a/mp3/wav, anything ffmpeg reads)
# optional: audio/<same name>.txt = correct transcript -> WER/CER is computed
# file names starting with en_ are treated as English, everything else as German
uv run bench.py run                  # -> results/run-<time>.md (+ .json)
uv run bench.py run --models parakeet_v3 cohere2_nano --vad-max-speech 25
```

---

## Research summary (Dec 2026)

### Runtimes usable from Flutter

| Runtime | Flutter package | Status | Models |
|---|---|---|---|
| **sherpa-onnx** | `sherpa_onnx` (official, k2-fsa) – **2.0.4**, 09 Dec 2026. The app is on ^1.13.1 | mature, Android + iOS + desktop, already used by the app | Whisper, Parakeet, Canary, Cohere Transcribe (incl. 2.0 Nano), Qwen3-ASR, Rumble-2, Nemotron streaming, Zipformer/Kroko, Moonshine, FireRed, Omnilingual, Vosk… |
| transcribe.cpp (ggml) | `transcribe_cpp` 0.2.0, 13 Dec 2026 | very new community wrapper (≈190 downloads). GPU on iOS, CPU only on Android | same families plus GigaAM, Canary 1B v2, Cohere 2.0 (full), Voxtral, Granite |
| whisper.cpp | `whisper_ggml` 2.14.1 | mature, file API, VAD | Whisper only |
| OS recognizers (Android SpeechRecognizer, iOS SpeechAnalyzer) | `speech_to_text` | mic input only, can't transcribe a voice-message **file** | – |
| Vosk (Kaldi) | `vosk_flutter` | old generation, clearly worse | – |

**Conclusion:** sherpa-onnx covers almost every relevant model, so we keep it. `transcribe_cpp` is the only way to reach GigaAM / Canary-1B-v2 / full Cohere 2.0, but the package is days old.

### German WER from published results (FLEURS de, clean read speech; lower is better)

| Model | German WER | Size (int8/q8) | In sherpa-onnx? |
|---|---|---|---|
| Cohere Transcribe 2.0 (2B) | 2.7–3.3 | ~2.3 GB | no (transcribe.cpp only) |
| GigaAM Multilingual v2 | 3.9 | ~0.8 GB | no (transcribe.cpp) |
| Whisper large-v3 | 4.1 | ~1.5 GB | yes (too big/slow for phone) |
| **Cohere Transcribe 2.0 Nano (450M)** | **4.4** | **0.49 GB** | **yes** |
| Canary 1B v2 | 4.5 | ~1.0 GB | no (transcribe.cpp) |
| **Whisper large-v3-turbo** | **4.5–4.7** | **0.54 GB** | **yes** |
| Cohere Transcribe 03-2026 (2B) | 4.8–5.1 | 1.6 GB | yes |
| **Parakeet TDT 0.6B v3** | **4.2–5.2** | **0.47 GB** | **yes** (fastest by far) |
| Whisper medium | 6.2 | 0.8 GB | yes |
| Qwen3-ASR 0.6B | 6.8 | 0.84 GB | yes |
| Canary 180M flash | 7.3 | 0.15 GB | yes |
| Whisper small (tried before) | 9.9 | 0.25 GB | yes |
| Nemotron 3.5 streaming 0.6B | 10–11 | 0.45 GB | yes (streaming) |
| NeMo stt_de FastConformer, Kroko DE (app today) | not on these benchmarks | 0.1 GB | yes |

These numbers come from clean read speech. Voice messages are spontaneous, mumbled, noisy and full of dialect, so absolute WER will be much higher and the ranking can change. That's why the bench exists.

Sources: [FLEURS-de comparison gist (2026-12-10)](https://gist.github.com/pskraemer11/ac1d514a4d32db55db978e53a426742c), [Open ASR Leaderboard paper](https://arxiv.org/html/2510.06961v4), [Cohere Transcribe 2 / Nano release](https://techcrunch.com/2026/12/07/cohere-updates-its-open-source-transcription-model-launches-a-nano-version/), [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx), [transcribe_cpp](https://pub.dev/packages/transcribe_cpp), [whisper_ggml](https://pub.dev/packages/whisper_ggml).

### Candidates in this bench (all sherpa-onnx, drop-in for the app)

| id | why |
|---|---|
| `nemo_de`, `kroko_de` | baselines = what the app ships today |
| `parakeet_v3` | strong German, extremely fast, same transducer type the app already supports |
| `cohere2_nano` | newest (7 Dec 2026), best German per MB on paper |
| `cohere_0326` | 2B upper bound, probably too heavy for phones |
| `whisper_turbo` | best Whisper that fits. Robust to noise, but slow decoder and can hallucinate |
| `canary_180m` | tiny fallback for old phones |
| `qwen3_06b`, `rumble2_flash` | LLM-style decoders, good with spontaneous speech? |
| `nemotron_stream` | the only modern **streaming** multilingual model (Kroko replacement) |
| `cohere2_full` | transcribe.cpp only. Best open German on paper, but 2B params / 2.2 GB, CPU-only on Android |
| `gigaam_multi` | transcribe.cpp only. GigaAM Multilingual v2, strong German on paper, 0.8 GB |

The transcribe.cpp models need the prebuilt native library in `tools/transcribe-cpp/` (from the v0.6.0 GitHub release) and the `transcribe-cpp` Python wheel.

---

## Results: 6 real WhatsApp voice messages (German, ~4 min, 566 words), 14 Dec 2026

WER % against hand-written transcripts (fillers dropped, number words → digits, punctuation/case ignored).
"padded VAD" = threshold 0.5 + each segment widened by up to 0.5 s, capped at the midpoint to the next segment (`--vad-threshold 0.5 --vad-pad 0.5`).
RTF measured on an i7-1260P with 2 threads (phone: expect 3–6× slower).

| model | engine / Flutter pkg | size | WER app VAD | **WER padded VAD** | RTF |
|---|---|---|---|---|---|
| Cohere Transcribe 2.0 (2B) | transcribe.cpp / `transcribe_cpp` | 2.2 GB | 23.4 | **21.2** | 0.41 |
| GigaAM Multilingual v2 | transcribe.cpp / `transcribe_cpp` | 0.8 GB | 26.7 | **24.2** | 0.25 |
| Cohere Transcribe 2.0 Nano | sherpa-onnx **master** (not in 2.0.4) | 0.49 GB | 26.3 | **24.6** | 0.14 |
| Cohere Transcribe 03-2026 | sherpa-onnx 2.0.4 | 1.6 GB | 33.4 | 25.9 | 0.31 |
| Parakeet TDT 0.6B v3 | sherpa-onnx 2.0.4 | 0.47 GB | 29.8 | 29.9 | 0.07 |
| Whisper large-v3-turbo | sherpa-onnx 2.0.4 | 0.54 GB | 39.4 | 35.7 | 0.57 |
| Rumble-2-Flash | sherpa-onnx 2.0.4 | 0.53 GB | 39.7 | 35.9 | 0.17 |
| Kroko DE streaming (**app today**) | sherpa-onnx | 0.07 GB | 36.6 | 36.6 | 0.02 |
| Canary 180M flash | sherpa-onnx 2.0.4 | 0.15 GB | 37.1 | 37.2 | 0.16 |
| Nemotron 3.5 streaming | sherpa-onnx 2.0.4 | 0.45 GB | 43.3 | 43.3 | 0.27 |
| Qwen3-ASR 0.6B | sherpa-onnx 2.0.4 | 0.84 GB | 48.8 | 47.1 | 0.31 |
| NeMo stt_de FastConformer (**app today**) | sherpa-onnx | 0.1 GB | 51.5 | 48.5 | 0.03 |

Observations:
- The app's current models are the weakest; every top candidate cuts errors by a third to a half.
- Whisper turbo silently drops whole stretches of speech; Qwen3-ASR garbles casual speech.
- Padded VAD helps the Cohere/GigaAM models (−2 to −7 points) and doesn't hurt the others. It's worth adopting in the app regardless of the model.
- With only 566 words, differences of ~2 points are within noise.
- Full transcripts: `results/run-*-all-*-rescored.md`.

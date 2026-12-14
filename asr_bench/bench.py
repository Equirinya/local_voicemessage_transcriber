"""ASR test bench: run candidate models over your own audio files.

Uses sherpa-onnx (the same runtime and the same .onnx files the Flutter app
would load), with the same VAD / streaming settings as lib/transcribe.dart.

  uv run bench.py list                      # show candidates
  uv run bench.py download [ids...]         # fetch models (all if no ids)
  uv run bench.py run [--models ids...]     # transcribe everything in audio/

Audio: put any ffmpeg-readable file in audio/ (ogg/opus/m4a/mp3/wav...).
Language: default --lang de; a file named en_*.ext is treated as English.
Reference (optional): audio/<name>.txt with the correct transcript -> WER/CER.
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent
MODELS_DIR = ROOT / "models"
AUDIO_DIR = ROOT / "audio"
RESULTS_DIR = ROOT / "results"
SR = 16000
RELEASE = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/"
VAD_URL = "https://huggingface.co/deepghs/silero-vad-onnx/resolve/main/silero_vad.onnx"  # same as the app
KROKO = "https://huggingface.co/csukuangfj/sherpa-onnx-streaming-zipformer-de-kroko-2025-08-06/resolve/main/"
HC = "https://huggingface.co/handy-computer/"  # transcribe.cpp GGUF builds
TC_LIB = ROOT / "tools/transcribe-cpp/transcribe-native-linux-x86_64-cpu-vulkan/libtranscribe.so"


@dataclass
class Model:
    id: str
    kind: str  # nemo_transducer | cohere | whisper | canary | qwen3 | streaming | tc (transcribe.cpp)
    desc: str
    size_mb: int
    archive: str | None = None  # sherpa-onnx asr-models release asset
    files: dict[str, str] = field(default_factory=dict)  # name -> url (instead of archive)
    langs: tuple[str, ...] = ("de", "en")
    model_type: str = ""  # for streaming transducers
    engine: str = "sherpa-onnx"


CANDIDATES = [
    # --- baselines (what the app has today) ---
    Model("nemo_de", "nemo_transducer", "BASELINE NeMo stt_de FastConformer (app today)", 103,
          "sherpa-onnx-nemo-transducer-stt_de_fastconformer_hybrid_large_pc-int8.tar.bz2", langs=("de",)),
    Model("kroko_de", "streaming", "BASELINE Kroko DE streaming zipformer (app today)", 150,
          files={f: KROKO + f for f in ("encoder.onnx", "decoder.onnx", "joiner.onnx", "tokens.txt")},
          langs=("de",), model_type="zipformer2"),
    # --- new candidates ---
    Model("parakeet_v3", "nemo_transducer", "NVIDIA Parakeet TDT 0.6B v3, 25 EU langs, very fast", 465,
          "sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8.tar.bz2"),
    Model("cohere2_nano", "cohere", "Cohere Transcribe 2.0 Nano (450M, Dec 2026), 14 langs", 492,
          "sherpa-onnx-cohere-transcribe-2.0-nano-int8.tar.bz2"),
    Model("cohere_0326", "cohere", "Cohere Transcribe 03-2026 (2B) - upper bound, heavy for phones", 1621,
          "sherpa-onnx-cohere-transcribe-14-lang-int8-2026-04-01.tar.bz2"),
    Model("whisper_turbo", "whisper", "Whisper large-v3-turbo", 537,
          "sherpa-onnx-whisper-turbo.tar.bz2"),
    Model("canary_180m", "canary", "NVIDIA Canary 180M flash (de/en/es/fr), tiny", 146,
          "sherpa-onnx-nemo-canary-180m-flash-en-es-de-fr-int8.tar.bz2"),
    Model("qwen3_06b", "qwen3", "Qwen3-ASR 0.6B (LLM-style decoder)", 837,
          "sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2"),
    Model("rumble2_flash", "qwen3", "Reson8 Rumble-2-Flash (Qwen3-ASR fine-tune, Dec 2026)", 533,
          "sherpa-onnx-rumble-2-flash-int8-2026-12-04.tar.bz2"),
    Model("nemotron_stream", "streaming", "NVIDIA Nemotron 3.5 streaming 0.6B (560 ms), multilingual", 453,
          "sherpa-onnx-nemotron-3.5-asr-streaming-0.6b-560ms-int8-2026-06-11.tar.bz2"),
    # --- transcribe.cpp only (Flutter: transcribe_cpp package) ---
    Model("cohere2_full", "tc", "Cohere Transcribe 2.0 (2B, Q8_0) - best open German on paper", 2243,
          files={"model.gguf": HC + "cohere-transcribe-2.0-gguf/resolve/main/cohere-transcribe-2.0-Q8_0.gguf"},
          engine="transcribe.cpp"),
    Model("gigaam_multi", "tc", "GigaAM Multilingual v2 RNN-T (776M, Q8_0), 21 langs", 789,
          files={"model.gguf": HC + "gigaam-multilingual-v2-e2e-rnnt-gguf/resolve/main/"
                                    "gigaam-multilingual-v2-e2e-rnnt-Q8_0.gguf"},
          engine="transcribe.cpp"),
]
BY_ID = {m.id: m for m in CANDIDATES}
QWEN_LANG = {"de": "German", "en": "English"}


# ─── download ────────────────────────────────────────────────────────────────

def _fetch(url: str, dest: Path) -> None:
    if dest.exists():
        return
    print(f"  ↓ {url}")
    tmp = dest.with_suffix(dest.suffix + ".part")
    with urllib.request.urlopen(url) as r, open(tmp, "wb") as f:
        shutil.copyfileobj(r, f, length=1 << 20)
    tmp.rename(dest)


def model_dir(m: Model) -> Path:
    return MODELS_DIR / m.id


def download(ids: list[str]) -> None:
    MODELS_DIR.mkdir(exist_ok=True)
    _fetch(VAD_URL, MODELS_DIR / "silero_vad.onnx")
    for mid in ids or [m.id for m in CANDIDATES]:
        m = BY_ID[mid]
        d = model_dir(m)
        if d.exists() and any(d.iterdir()):
            print(f"✓ {m.id} already present")
            continue
        print(f"→ {m.id} (~{m.size_mb} MB)")
        d.mkdir(parents=True, exist_ok=True)
        if m.archive:
            arc = MODELS_DIR / m.archive
            _fetch(RELEASE + m.archive, arc)
            with tarfile.open(arc) as t:
                t.extractall(d, filter="data")
            arc.unlink()
            # flatten the single top-level folder
            subs = [p for p in d.iterdir() if p.is_dir()]
            if len(subs) == 1 and not any(p.is_file() for p in d.iterdir()):
                for p in subs[0].iterdir():
                    p.rename(d / p.name)
                subs[0].rmdir()
        for name, url in m.files.items():
            _fetch(url, d / name)


# ─── recognizers ─────────────────────────────────────────────────────────────

def _pick(d: Path, stem: str) -> str:
    """Prefer <stem>.int8.onnx, else <stem>.onnx, else any <stem>*.onnx."""
    for pat in (f"{stem}.int8.onnx", f"{stem}.onnx", f"*{stem}*.int8.onnx", f"*{stem}*.onnx"):
        hits = sorted(d.glob(pat))
        if hits:
            return str(hits[0])
    raise FileNotFoundError(f"no {stem}*.onnx in {d}")


def build(m: Model, lang: str, threads: int):
    """Streaming kinds return a sherpa OnlineRecognizer; others a decode(samples) -> str function."""
    d = model_dir(m)
    if m.kind == "tc":
        import os
        os.environ.setdefault("TRANSCRIBE_LIBRARY", str(TC_LIB))
        import transcribe_cpp as tc

        model = tc.Model(str(d / "model.gguf"), backend="cpu")  # Android build is CPU-only too
        session = model.session(n_threads=threads)

        def decode_tc(x: np.ndarray) -> str:
            return session.run(np.ascontiguousarray(x, dtype=np.float32), language=lang).text

        decode_tc.keep = (model, session)  # keep alive
        return decode_tc

    rec = _build_sherpa(m, d, lang, threads)
    if m.kind == "streaming":
        return rec

    def decode(x: np.ndarray) -> str:
        s = rec.create_stream()
        if m.kind == "qwen3":
            s.set_option("language", QWEN_LANG.get(lang, ""))
        s.accept_waveform(SR, x)
        rec.decode_stream(s)
        return s.result.text

    return decode


def _build_sherpa(m: Model, d: Path, lang: str, threads: int):
    import sherpa_onnx as so

    tok = str(d / "tokens.txt")
    if m.kind == "nemo_transducer":
        return so.OfflineRecognizer.from_transducer(
            encoder=_pick(d, "encoder"), decoder=_pick(d, "decoder"), joiner=_pick(d, "joiner"),
            tokens=tok, num_threads=threads, model_type="nemo_transducer")
    if m.kind == "cohere":
        return so.OfflineRecognizer.from_cohere_transcribe(
            encoder=_pick(d, "encoder"), decoder=_pick(d, "decoder"), tokens=tok,
            num_threads=threads, language=lang)
    if m.kind == "whisper":
        return so.OfflineRecognizer.from_whisper(
            encoder=_pick(d, "encoder"), decoder=_pick(d, "decoder"),
            tokens=str(next(d.glob("*tokens.txt"))), num_threads=threads, language=lang, task="transcribe")
    if m.kind == "canary":
        return so.OfflineRecognizer.from_nemo_canary(
            encoder=_pick(d, "encoder"), decoder=_pick(d, "decoder"), tokens=tok,
            src_lang=lang, tgt_lang=lang, num_threads=threads)
    if m.kind == "qwen3":
        return so.OfflineRecognizer.from_qwen3_asr(
            conv_frontend=_pick(d, "conv_frontend"), encoder=_pick(d, "encoder"), decoder=_pick(d, "decoder"),
            tokenizer=str(d / "tokenizer"), num_threads=threads, max_new_tokens=256)
    if m.kind == "streaming":
        return so.OnlineRecognizer.from_transducer(
            encoder=_pick(d, "encoder"), decoder=_pick(d, "decoder"), joiner=_pick(d, "joiner"),
            tokens=tok, num_threads=threads, model_type=m.model_type,
            enable_endpoint_detection=True, rule1_min_trailing_silence=1.5,
            rule2_min_trailing_silence=1.2, rule3_min_utterance_length=90.0)
    raise ValueError(m.kind)


# ─── transcription (mirrors lib/transcribe.dart) ─────────────────────────────

def offline_with_vad(decode, samples: np.ndarray, vad_args) -> list[str]:
    import sherpa_onnx as so

    if getattr(vad_args, "no_vad", False):  # whole message in one go
        t = decode(samples).strip()
        return [t] if t else []

    cfg = so.VadModelConfig()
    cfg.silero_vad.model = str(MODELS_DIR / "silero_vad.onnx")
    cfg.silero_vad.threshold = vad_args.vad_threshold
    cfg.silero_vad.min_speech_duration = 0.5
    cfg.silero_vad.min_silence_duration = vad_args.vad_min_silence
    cfg.silero_vad.max_speech_duration = vad_args.vad_max_speech
    cfg.sample_rate = SR
    vad = so.VoiceActivityDetector(cfg, buffer_size_in_seconds=max(60, len(samples) / SR + 5))

    segs: list[tuple[int, int]] = []  # (start, end) sample indices

    def drain():
        while not vad.empty():
            seg = vad.front
            segs.append((seg.start, seg.start + len(seg.samples)))
            vad.pop()

    w = cfg.silero_vad.window_size
    for i in range(0, len(samples), w):
        vad.accept_waveform(samples[i:i + w])
        drain()
    vad.flush()
    drain()

    # Pad each segment, but never past the midpoint of the gap to its neighbour (no overlap / double words).
    p = int(vad_args.vad_pad * SR)
    out: list[str] = []
    for k, (a, b) in enumerate(segs):
        lo = max(0, a - p) if k == 0 else max(a - p, (segs[k - 1][1] + a) // 2)
        hi = min(len(samples), b + p) if k == len(segs) - 1 else min(b + p, (b + segs[k + 1][0]) // 2)
        t = decode(np.ascontiguousarray(samples[lo:hi], dtype=np.float32)).strip()
        if t:
            out.append(t)
    return out


def streaming(rec, samples: np.ndarray) -> list[str]:
    pad = np.zeros(SR // 2, dtype=np.float32)
    x = np.concatenate([pad, samples, np.zeros(SR // 2, dtype=np.float32)])
    s = rec.create_stream()
    out, chunk = [], SR // 10
    for i in range(0, len(x), chunk):
        s.accept_waveform(SR, x[i:i + chunk])
        while rec.is_ready(s):
            rec.decode_stream(s)
        if rec.is_endpoint(s):
            t = rec.get_result(s).strip()
            if t:
                out.append(t)
            rec.reset(s)
    s.input_finished()
    while rec.is_ready(s):
        rec.decode_stream(s)
    t = rec.get_result(s).strip()
    if t:
        out.append(t)
    return out


# ─── scoring ─────────────────────────────────────────────────────────────────

FILLERS = {"äh", "ähm", "öhm", "hm", "hmm", "mhm", "mm", "mmh", "uh", "um", "uhm"}
NUMS = {w: str(i) for i, w in enumerate(
    "null eins zwei drei vier fünf sechs sieben acht neun zehn elf zwölf dreizehn vierzehn fünfzehn "
    "sechzehn siebzehn achtzehn neunzehn zwanzig".split())}


def norm(t: str) -> str:
    """Lowercase, drop punctuation and fillers, number words 0-20 -> digits (applied to ref and hyp)."""
    t = re.sub(r"[^\w\s']|_", " ", t.lower())
    words = [NUMS.get(w, w).replace("ß", "ss") for w in t.split() if w not in FILLERS]
    return " ".join(words)


def score(ref: str, hyp: str) -> tuple[float, float]:
    import jiwer

    r, h = norm(ref), norm(hyp)
    return jiwer.wer(r, h) * 100, jiwer.cer(r, h) * 100


def load_audio(p: Path) -> np.ndarray:
    raw = subprocess.run(
        ["ffmpeg", "-nostdin", "-v", "error", "-i", str(p), "-ac", "1", "-ar", str(SR), "-f", "f32le", "-"],
        check=True, capture_output=True).stdout
    return np.frombuffer(raw, dtype=np.float32).copy()


def run(args) -> None:
    audio_dir = Path(args.audio_dir)
    audios = sorted(p for p in audio_dir.glob("*") if p.is_file() and p.suffix.lower() not in (".txt", ".md"))
    if not audios:
        sys.exit(f"No audio in {audio_dir}")
    models = [BY_ID[i] for i in (args.models or [m.id for m in CANDIDATES])]
    models = [m for m in models if model_dir(m).exists()] or sys.exit("No models downloaded")
    RESULTS_DIR.mkdir(exist_ok=True)

    rows = []  # dicts
    for a in audios:
        lang = "en" if a.name.lower().startswith("en_") else args.lang
        ref_p = a.with_suffix(".txt")
        ref = ref_p.read_text().strip() if ref_p.exists() else None
        x = load_audio(a)
        dur = len(x) / SR
        print(f"\n■ {a.name}  ({dur:.1f}s, {lang}{', has reference' if ref else ''})")
        for m in models:
            if lang not in m.langs:
                continue
            try:
                t0 = time.perf_counter()
                rec = build(m, lang, args.threads)
                t_load = time.perf_counter() - t0
                t0 = time.perf_counter()
                segs = streaming(rec, x) if m.kind == "streaming" else offline_with_vad(rec, x, args)
                t = time.perf_counter() - t0
            except Exception as e:  # keep going with the other models
                print(f"  ✗ {m.id}: {e}")
                rows.append(dict(audio=a.name, model=m.id, error=str(e)))
                continue
            text = " ".join(segs)
            row = dict(audio=a.name, model=m.id, lang=lang, dur=dur, rtf=t / dur, load=t_load, text=text,
                       segments=segs)
            if ref:
                row["wer"], row["cer"] = score(ref, text)
            rows.append(row)
            q = f"WER {row['wer']:5.1f}%  " if ref else ""
            print(f"  {m.id:16s} {q}RTF {row['rtf']:.3f}  | {text[:110]}")
            del rec

    stamp = time.strftime("%Y%m%d-%H%M%S") + (f"-{args.tag}" if args.tag else "")
    (RESULTS_DIR / f"run-{stamp}.json").write_text(json.dumps(rows, ensure_ascii=False, indent=1))
    report = RESULTS_DIR / f"run-{stamp}.md"
    report.write_text(make_report(rows, models, audios, args))
    print(f"\nReport: {report}")


def make_report(rows, models, audios, args) -> str:
    ok = [r for r in rows if "error" not in r]
    L = [f"# ASR bench – {time.strftime('%Y-%m-%d %H:%M')}",
         f"threads={args.threads}, VAD thr={args.vad_threshold} min_sil={args.vad_min_silence}s "
         f"max_speech={args.vad_max_speech}s pad={args.vad_pad}s no_vad={getattr(args, 'no_vad', '?')}. RTF = processing time / audio length on this PC "
         "(expect roughly 3-6x slower on a phone).", "", "## Summary", "",
         "| model | avg WER % | avg CER % | avg RTF | load s | files |", "|---|---|---|---|---|---|"]
    for m in models:
        rs = [r for r in ok if r["model"] == m.id]
        if not rs:
            continue
        w = [r["wer"] for r in rs if "wer" in r]
        c = [r["cer"] for r in rs if "cer" in r]
        f = lambda v: f"{np.mean(v):.1f}" if v else "–"
        L.append(f"| {m.id} | {f(w)} | {f(c)} | {np.mean([r['rtf'] for r in rs]):.3f} | "
                 f"{np.mean([r['load'] for r in rs]):.1f} | {len(rs)} |")
    for a in audios:
        L += ["", f"## {a.name}", ""]
        ref_p = a.with_suffix(".txt")
        if ref_p.exists():
            L += [f"**reference:** {ref_p.read_text().strip()}", ""]
        for r in rows:
            if r["audio"] != a.name:
                continue
            if "error" in r:
                L.append(f"- **{r['model']}** – error: {r['error']}")
            else:
                q = f" (WER {r['wer']:.1f}%)" if "wer" in r else ""
                L.append(f"- **{r['model']}**{q}: {r['text']}")
    return "\n".join(L) + "\n"


def rescore(paths: list[str]) -> None:
    """Re-score saved run-*.json files against the current audio/*.txt references."""
    files = [Path(p) for p in paths] or sorted(RESULTS_DIR.glob("run-*.json"))
    for f in files:
        if "smoke" in f.name or "rescored" in f.name:
            continue
        rows = json.loads(f.read_text())
        names = sorted({r["audio"] for r in rows})
        audios = [AUDIO_DIR / n for n in names]
        for r in rows:
            ref_p = (AUDIO_DIR / r["audio"]).with_suffix(".txt")
            ref = ref_p.read_text().strip() if ref_p.exists() else ""
            r.pop("wer", None), r.pop("cer", None)
            if ref and "error" not in r:
                r["wer"], r["cer"] = score(ref, r["text"])
        ids = list(dict.fromkeys(r["model"] for r in rows))
        models = [BY_ID[i] for i in ids if i in BY_ID]
        args = argparse.Namespace(threads="?", vad_threshold="?", vad_min_silence="?", vad_max_speech="?", vad_pad="?")
        m = re.search(r"run-\d+-\d+-?(.*)\.json", f.name)
        out = f.with_name(f.stem + "-rescored.md")
        rep = make_report(rows, models, audios, args).replace("# ASR bench", f"# ASR bench ({m.group(1) if m else ''}, rescored)", 1)
        out.write_text(rep)
        f.with_name(f.stem + "-rescored.json").write_text(json.dumps(rows, ensure_ascii=False, indent=1))
        print(out)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list")
    dl = sub.add_parser("download")
    dl.add_argument("ids", nargs="*")
    rs = sub.add_parser("rescore")
    rs.add_argument("files", nargs="*")
    r = sub.add_parser("run")
    r.add_argument("--models", nargs="*")
    r.add_argument("--lang", default="de")
    r.add_argument("--audio-dir", default=str(AUDIO_DIR))
    r.add_argument("--threads", type=int, default=2, help="2 = same as the app")
    r.add_argument("--vad-threshold", type=float, default=0.6)
    r.add_argument("--vad-min-silence", type=float, default=1.2)
    r.add_argument("--vad-max-speech", type=float, default=15.0)
    r.add_argument("--vad-pad", type=float, default=0.0, help="seconds of audio added before/after each VAD segment")
    r.add_argument("--tag", default="", help="suffix for the report file name")
    r.add_argument("--no-vad", action="store_true", help="decode each message in one piece (offline models)")
    args = ap.parse_args()

    if args.cmd == "list":
        for m in CANDIDATES:
            mark = "✓" if model_dir(m).exists() else " "
            print(f"{mark} {m.id:16s} {m.size_mb:5d} MB  {m.engine:14s} {m.desc}")
    elif args.cmd == "download":
        bad = [i for i in args.ids if i not in BY_ID]
        if bad:
            sys.exit(f"unknown ids: {bad}")
        download(args.ids)
    elif args.cmd == "rescore":
        rescore(args.files)
    else:
        run(args)


if __name__ == "__main__":
    main()

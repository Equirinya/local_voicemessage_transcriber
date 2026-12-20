"""Summarise a phone benchmark (tool/phone_bench.sh): speed per model and thread count, plus WER
against the reference transcripts in asr_bench/audio (same scoring as asr_bench/bench.py)."""
import json
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "asr_bench"))
import bench  # noqa: E402

rows = json.loads(Path(sys.argv[1]).read_text())
groups = defaultdict(list)
for r in rows:
    groups[(r["model"], r["threads"])].append(r)

lines = [
    f"Phone benchmark {Path(sys.argv[1]).name}: {len({r['audio'] for r in rows})} files.",
    "RTF = recognition time / audio length (lower is faster); load = model load; first = time until the first text.",
    "",
    "| model | threads | WER % | RTF | load s | first text s | word times |",
    "|---|---|---|---|---|---|---|",
]
for (model, threads), rs in sorted(groups.items()):
    audio = sum(r["audio_ms"] for r in rs)
    rtf = sum(r["decode_ms"] for r in rs) / audio
    wers = []
    for r in rs:
        ref = ROOT / "asr_bench/audio" / (Path(r["audio"]).stem + ".txt")
        if ref.exists() and ref.read_text().strip():
            wers.append(bench.score(ref.read_text(), r["text"])[0])
    wer = f"{sum(wers) / len(wers):.1f}" if wers else "-"
    load = sum(r["load_ms"] for r in rs) / len(rs) / 1000
    first = sum(r["first_segment_ms"] or 0 for r in rs) / len(rs) / 1000
    wt = f"{sum(r['segments_with_word_times'] for r in rs)}/{sum(r['segments'] for r in rs)}"
    lines.append(f"| {model} | {threads} | {wer} | {rtf:.3f} | {load:.1f} | {first:.1f} | {wt} |")

report = "\n".join(lines)
print(report)
Path(sys.argv[1]).with_suffix(".md").write_text(report + "\n")

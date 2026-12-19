"""Rank a bounded grid on development data, then record the selected configuration."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys

root = Path(__file__).resolve().parents[1]

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--model", default="qwen2.5-coder:7b")
    parser.add_argument("--seconds", type=int, default=80)
    parser.add_argument("--task", action="append", default=[])
    parser.add_argument("--evaluate", action="store_true")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    binary = args.output / "pebble-frozen"
    binary.write_bytes((root / "pebble").read_bytes())
    binary.chmod(0o700)
    common = [sys.executable, str(root / "scripts/phase4-eval.py"), "--binary", str(binary),
              "--verifier", str(binary), "--model", args.model, "--seconds", str(args.seconds)]
    results = []
    for profile, context in [("overdrive", 3500), ("overdrive", 6500), ("decompose", 6500)]:
        output = args.output / f"dev-{profile}-{context}"
        flags = ["--profile", profile, "--context-bytes", str(context)]
        task_flags = [item for task in args.task for item in ("--task", task)]
        subprocess.run([*common, *flags, *task_flags, "--partition", "development", "--output", str(output)], check=True)
        rows = [json.loads(line) for line in (output / "results.jsonl").read_text().splitlines()]
        results.append({"profile":profile, "context_bytes":context,
            "passed":sum(row["held_check_passed"] for row in rows),
            "tokens":sum(row.get("charged_output_tokens", 0) or 0 for row in rows),
            "elapsed_ms":sum(row.get("elapsed_ms", 0) for row in rows)})
    winner = min(results, key=lambda row: (-row["passed"], row["tokens"], row["elapsed_ms"],
                                          row["profile"], row["context_bytes"]))
    (args.output / "selection.json").write_text(json.dumps({"selected":winner,"development":results,
        "binary_sha256":hashlib.sha256(binary.read_bytes()).hexdigest()}, indent=2))
    if args.evaluate:
        subprocess.run([*common, "--partition", "evaluation", "--profile", winner["profile"],
                        "--context-bytes", str(winner["context_bytes"]),
                        "--output", str(args.output / "held-out")], check=True)

if __name__ == "__main__":
    main()

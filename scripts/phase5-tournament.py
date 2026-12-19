"""Build local, per-task capability profiles from the versioned fixtures."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import urllib.request

repo = Path(__file__).resolve().parents[1]

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", nargs="+")
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--seconds", type=int, default=45)
    parser.add_argument("--tokens", type=int, default=3000)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    with urllib.request.urlopen("http://127.0.0.1:11434/api/tags", timeout=5) as response:
        installed = {m["name"]: m for m in json.load(response)["models"]}
    profiles = []
    for index, tag in enumerate(args.model):
        if tag not in installed:
            raise SystemExit(f"Model must already be installed: {tag}")
        trials = []
        for partition, tasks in [("development", ["delimiter", "json-summary"]),
                                 ("evaluation", ["python-histogram"])]:
            folder = args.output / f"{index}-{partition}"
            flags = [arg for task in tasks for arg in ("--task", task)]
            subprocess.run([sys.executable, str(repo / "scripts/phase4-eval.py"),
                            "--profile", "standalone", "--model", tag, "--partition", partition,
                            "--seconds", str(args.seconds), "--tokens", str(args.tokens),
                            "--output", str(folder), *flags], check=True)
            for line in (folder / "results.jsonl").read_text().splitlines():
                trial = json.loads(line)
                held = json.loads((folder / f"{trial['task']}-{trial['trial']}" / "holdout.json").read_text())
                trial["partition"] = partition
                trial["nim_compiled"] = "[SuccessX]" in held.get("output", "") if trial["task"] != "python-histogram" else None
                trials.append(trial)
        model = installed[tag]
        profiles.append({"tag": tag, "digest": model["digest"], "bytes": model.get("size"),
                         "quantization": model.get("details", {}).get("quantization_level"),
                         "trials": trials, "passed": sum(t["held_check_passed"] for t in trials)})
        (args.output / "capability-profiles.json").write_text(json.dumps(profiles, indent=2))
if __name__ == "__main__":
    main()

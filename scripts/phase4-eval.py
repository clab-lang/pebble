"""Run a frozen configuration under independent final checks."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import time
import urllib.request

repo = Path(__file__).resolve().parents[1]

def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def standalone(task, project, args, run):
    prompt = json.dumps({"objective": task["objective"], "existing_files": task["files"]})
    payload = {
        "model": args.model, "stream": False, "think": False,
        "options": {"seed": 42, "num_ctx": 8192, "num_predict": min(4096, args.tokens), "temperature": 0.2},
        "format": {"type": "object", "required": ["files"], "properties": {"files": {
            "type": "array", "maxItems": 8, "items": {"type": "object", "required": ["path", "text"],
            "properties": {"path": {"type": "string"}, "text": {"type": "string"}}}}}},
        "messages": [{"role": "system", "content": "Solve the task in one response. Return files as an array of path and full text. Use relative root filenames and do not make claims about tests."},
                     {"role": "user", "content": prompt}],
    }
    started = time.monotonic()
    status = {"model_calls": 1, "tool_calls": 0, "repair_rounds": 0}
    try:
        req = urllib.request.Request("http://127.0.0.1:11434/api/chat", data=json.dumps(payload).encode(),
                                     headers={"Content-Type": "application/json"}, method="POST")
        with urllib.request.urlopen(req, timeout=args.seconds) as reply:
            answer = json.load(reply)
        (run / "standalone-response.json").write_text(json.dumps(answer))
        status.update(prompt_tokens=answer.get("prompt_eval_count"), charged_output_tokens=answer.get("eval_count"),
                      load_ns=answer.get("load_duration"), eval_ns=answer.get("eval_duration"),
                      prefill_ns=answer.get("prompt_eval_duration"))
        files = json.loads(answer["message"]["content"])["files"]
        seen = set()
        for file in files[:8]:
            name, content = file["path"], file["text"]
            if (not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,79}", name)
                    or name in seen or not isinstance(content, str) or len(content.encode()) > 32768):
                raise ValueError("invalid standalone output path or content")
            seen.add(name)
            (project / name).write_text(content)
        code = 0
    except (OSError, KeyError, ValueError, TypeError) as error:
        (run / "standalone-error.txt").write_text(str(error))
        code = 1
    status["elapsed_ms"] = round((time.monotonic() - started) * 1000)
    return code, status

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=repo / "pebble")
    parser.add_argument("--verifier", type=Path, default=repo / "pebble")
    parser.add_argument("--model", default="qwen2.5-coder:7b")
    parser.add_argument("--partition", choices=["development", "evaluation"], required=True)
    parser.add_argument("--task", action="append", default=[])
    parser.add_argument("--profile", choices=["standalone", "scout", "single-persistent", "swarm", "overdrive", "decompose"], default="overdrive")
    parser.add_argument("--repeat", type=int, choices=range(1, 6), default=1)
    parser.add_argument("--seconds", type=int, default=80)
    parser.add_argument("--context-bytes", type=int)
    parser.add_argument("--cascade", action="store_true")
    parser.add_argument("--no-rules", action="store_true")
    parser.add_argument("--no-knowledge", action="store_true")
    parser.add_argument("--tokens", type=int, default=10000)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    suite = repo / "benchmarks/phase4/tasks.json"
    tasks = [t for t in json.loads(suite.read_text()) if t["partition"] == args.partition
             and (not args.task or t["id"] in args.task)]
    if not tasks:
        parser.error("no tasks match the selected partition")
    args.output.mkdir(parents=True, exist_ok=False)
    frozen = args.output / "pebble-frozen"
    frozen.write_bytes(args.binary.read_bytes())
    frozen.chmod(0o700)
    models = json.load(urllib.request.urlopen("http://127.0.0.1:11434/api/tags", timeout=3))
    model = next((m for m in models["models"] if m.get("name") == args.model), None)
    if model is None:
        parser.error("model is not installed in the local catalog")
    profile = {
        "standalone": [],
        "scout": ["--mode=scout", "--single-agent"],
        "single-persistent": ["--mode=overdrive", "--single-agent"],
        "swarm": ["--mode=swarm"],
        "overdrive": ["--mode=overdrive"],
        "decompose": ["--mode=overdrive", "--decompose", "--unit-compile"],
    }[args.profile]
    for active, flag in [(args.cascade, "--cascade"), (args.no_rules, "--no-rules"),
                         (args.no_knowledge, "--no-knowledge")]:
        if active:
            profile.append(flag)
    if args.context_bytes is not None:
        profile.append(f"--context-bytes={args.context_bytes}")
    config = {"version": 1, "binary_sha256": sha(frozen), "suite_sha256": sha(suite),
              "model": args.model, "digest": model.get("digest"), "seed": 42,
              "toolchain": subprocess.check_output(["nim", "--version"], text=True).splitlines()[0],
              "profile": profile, "seconds": args.seconds, "tokens": args.tokens,
              "partition": args.partition, "tasks": [t["id"] for t in tasks], "repeat": args.repeat}
    (args.output / "configuration.json").write_text(json.dumps(config, indent=2))
    with (args.output / "results.jsonl").open("w") as report:
        for task in tasks:
            for index in range(args.repeat):
                run = args.output.resolve() / f"{task['id']}-{index}"
                run.mkdir()
                project = run / "project"
                project.mkdir()
                for name, contents in task["files"].items():
                    (project / name).write_text(contents)
                env = {**os.environ, "XDG_STATE_HOME": str(run / "state")}
                if args.profile == "standalone":
                    code, status = standalone(task, project, args, run)
                else:
                    command = [str(frozen.resolve()), "swarm", "objective", "run", str(project),
                               task["objective"], "--edit", *profile, "--model=" + args.model,
                               "--seconds=" + str(args.seconds), "--tokens=" + str(args.tokens),
                               "--check", "--", "/usr/bin/sh", "-ec", task["public"]]
                    result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=args.seconds + 20)
                    (run / "stdout").write_text(result.stdout)
                    (run / "trace").write_text(result.stderr)
                    match = re.search(r"^Objective (objective-[A-Za-z0-9-]+)", result.stderr, re.M)
                    code = result.returncode
                    status = {}
                    if match:
                        read = subprocess.run([str(frozen.resolve()), "swarm", "objective", "status",
                                               match[1], "--json"], env=env, capture_output=True, text=True)
                        if read.returncode == 0:
                            status = json.loads(read.stdout)
                # Separate process and state. Hidden assertions never appear in the agent's argv or log.
                env["XDG_STATE_HOME"] = str(run / "holdout-state")
                with (run / "holdout.json").open("w") as log:
                    evaluated = subprocess.run([str(args.verifier.resolve()), "swarm", "objective",
                                                "verify", str(project), "--", "/usr/bin/sh",
                                                "-ec", task["private"]], env=env, stdout=log, timeout=140)
                row = {"task": task["id"], "trial": index, "return_code": code,
                       "held_check_passed": evaluated.returncode == 0, **status}
                report.write(json.dumps(row) + "\n")
                report.flush()
                print(json.dumps(row), flush=True)

if __name__ == "__main__":
    main()

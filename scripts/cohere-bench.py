#!/usr/bin/env python3
"""Verify public inputs and publish a fresh iOS benchmark result."""

import hashlib
import json
from pathlib import Path
import sys
import tempfile

CLIPS = {
    "fleurs-en.wav": "7835bd6ffb54ce38a2a9bcde3905ba424faed94d50a474f21a9cbe9209b869df",
    "jfk.wav": "59dfb9a4acb36fe2a2affc14bacbee2920ff435cb13cc314a08c13f66ba7860e",
}


def check(path, expected):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    if digest.hexdigest() != expected:
        raise SystemExit(f"Unexpected digest for {path.name}")


def verify(clips, model):
    for name, digest in CLIPS.items():
        check(clips / name, digest)
    if model != "installed":
        models = json.loads(Path(__file__).with_name("ci-models.json").read_text())["models"]
        nano = next(m for m in models if m["id"] == "cohere-transcribe-2-nano-q4km-v1")
        check(Path(model), nano["sourceSha256"])


def collect(mode, log, simulator, target):
    smoke = mode == "simulator"
    if smoke and simulator.is_file():
        data = simulator.read_text()
        simulator.unlink()
    else:
        text = log.read_text(errors="replace")
        begin, end = "COHERE_WARM_BENCH_BEGIN", "COHERE_WARM_BENCH_END"
        if text.count(begin) != 1 or text.count(end) != 1 or text.index(begin) >= text.index(end):
            raise SystemExit(f"Expected one benchmark result in {log}")
        data = text.split(begin, 1)[1].split(end, 1)[0].strip()
    report = json.loads(data)
    if report.get("isSimulatorSmoke") is not smoke or not report.get("runs"):
        raise SystemExit("Missing result or wrong device type")
    for run in report["runs"]:
        clips = run["clips"]
        if not run["backendMatchedRequest"] or [clip["name"] for clip in clips] != list(CLIPS):
            raise SystemExit("Unexpected processor or fixtures")
        if any(clip["partial"] or not clip["stableAcrossPasses"] for clip in clips):
            raise SystemExit("Partial or unstable result")
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=target.parent, delete=False) as temp:
        temp.write(data.strip() + "\n")
    Path(temp.name).replace(target)


if __name__ == "__main__":
    if sys.argv[1] == "verify":
        verify(Path(sys.argv[2]), sys.argv[3])
    elif sys.argv[1] == "collect":
        collect(sys.argv[2], *map(Path, sys.argv[3:]))
    else:
        raise SystemExit("Expected verify or collect")

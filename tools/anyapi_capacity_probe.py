#!/usr/bin/env python3
"""Sample AnyAPI's shared free-tier pool and record whether it has capacity.

AnyAPI's free tier is not a per-account allowance: a 429 comes back as
`{"type": "free_tier_capacity", "message": "...free-tier daily cap is shared across users"}`
with `x-should-retry: false`, and no reset header. When the global pool is free the same call
returns 200. This probe samples it and appends one JSON line per run so we can see whether the
pool ever opens up, instead of guessing from a single 429.

Usage:
    python3 tools/anyapi_capacity_probe.py             # one sample
    python3 tools/anyapi_capacity_probe.py --attempts 5 --gap 60   # five samples a minute apart
"""

from __future__ import annotations

import argparse
import json
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
LOG = REPO_ROOT / "reports" / "anyapi_capacity.jsonl"
PASSES = Path.home() / "dbpasses.txt"
BASE = "https://api.anyapi.ai/v1"
MODELS = ("nvidia/nemotron-3.5-lightning:free", "google/gemma-4-26b-a4b-it:free")


def load_key() -> str | None:
    lines = PASSES.read_text(encoding="utf-8", errors="replace").splitlines()
    for i, line in enumerate(lines):
        if line.strip().upper().startswith("ANYAPI"):
            for candidate in lines[i + 1: i + 4]:
                value = candidate.strip()
                if value and not value.startswith("http"):
                    return value.split(" #")[0].strip()
    return None


def probe(key: str, model: str) -> dict:
    body = json.dumps(
        {"model": model, "messages": [{"role": "user", "content": "Say OK"}], "max_tokens": 8}
    ).encode()
    request = urllib.request.Request(
        f"{BASE}/chat/completions",
        data=body,
        headers={
            "Content-Type": "application/json",
            "Authorization": f"Bearer {key}",
            "User-Agent": "Mozilla/5.0",
        },
        method="POST",
    )
    started = time.time()
    try:
        with urllib.request.urlopen(request, timeout=40) as response:
            payload = json.loads(response.read().decode())
            choice = (payload.get("choices") or [{}])[0]
            return {
                "http": response.getcode(),
                "content": bool((choice.get("message") or {}).get("content")),
                "kind": "ok",
                "ms": int((time.time() - started) * 1000),
            }
    except urllib.error.HTTPError as error:
        raw = error.read().decode()
        kind = "unknown"
        try:
            kind = (json.loads(raw).get("error") or {}).get("type") or "unknown"
        except Exception:
            pass
        return {
            "http": error.code,
            "content": False,
            "kind": kind,
            "body": raw[:180].replace("\n", " "),
            "ms": int((time.time() - started) * 1000),
        }
    except Exception as error:
        return {"http": 0, "content": False, "kind": f"{type(error).__name__}", "ms": 0}


def sample(key: str, model: str) -> dict:
    record = {
        "checked_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "model": model,
        **probe(key, model),
    }
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a", encoding="utf-8") as handle:
        handle.write(json.dumps(record) + "\n")
    return record


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--attempts", type=int, default=1)
    parser.add_argument("--gap", type=int, default=60, help="seconds between attempts")
    args = parser.parse_args()

    key = load_key()
    if not key:
        print("ANYAPI key not found in ~/dbpasses.txt")
        return 1

    opened = 0
    for attempt in range(1, args.attempts + 1):
        results = [sample(key, model) for model in MODELS]
        for result in results:
            mark = "OPEN " if result["http"] == 200 and result["content"] else "closed"
            print(f"{result['checked_at']} {mark} {result['model']:42s} http={result['http']} kind={result['kind']}")
        opened += sum(1 for r in results if r["http"] == 200 and r["content"])
        if attempt < args.attempts:
            time.sleep(args.gap)

    print(f"\nsamples={args.attempts * len(MODELS)} successes={opened} log={LOG}")
    return 0 if opened or not args.attempts else 2


if __name__ == "__main__":
    sys.exit(main())

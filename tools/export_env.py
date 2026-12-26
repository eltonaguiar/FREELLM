#!/usr/bin/env python3
"""Render the proxy's key environment from ~/dbpasses.txt for systemd.

`tools/start_litellm_proxy.sh` exports keys with its inline `parse_key` calls, which only
work when the launcher is the parent process. Under systemd the launcher is not in the
picture, so this script reproduces the same mapping — it reads the `parse_key "<LABEL>"
<ENV_NAME>` lines straight out of the launcher (one source of truth), resolves each label in
`~/dbpasses.txt` with the launcher's own rules, and writes an `EnvironmentFile` for the unit.

Rules (identical to the shell version):
  * the label matches when a trimmed line *starts with* it (dbpasses annotates labels);
  * the value is the next non-empty line that is not a header, a `name:` continuation, a URL
    or a `==` banner — with a trailing `  # comment` stripped.

Only variables the given config actually references (`os.environ/NAME`) are emitted, so the
file stays small. Secrets never enter the repo: the output defaults to
`~/.config/freellm/proxy.env` with mode 0600.

Usage:
    python3 tools/export_env.py --config litellm_config.runtime.yaml \
        --out ~/.config/freellm/proxy.env [--launcher tools/start_litellm_proxy.sh]
"""

from __future__ import annotations

import argparse
import os
import re
import sys
from pathlib import Path

DEFAULT_LAUNCHER = Path(__file__).resolve().parent / "start_litellm_proxy.sh"
DBPASSES = Path.home() / "dbpasses.txt"


def parse_key_lines(launcher: Path) -> list[tuple[str, str]]:
    """Extract (label, env_name) pairs from the launcher's parse_key invocations."""
    text = launcher.read_text(encoding="utf-8", errors="replace")
    pairs: list[tuple[str, str]] = []
    for match in re.finditer(r'^\s*parse_key\s+"([^"]+)"\s+([A-Z][A-Z0-9_]*)\s*(?:#.*)?$', text, re.M):
        pairs.append((match.group(1), match.group(2)))
    return pairs


def resolve(label: str, lines: list[str]) -> str | None:
    """Find the value for `label` using the launcher's rules."""
    for index, raw in enumerate(lines):
        line = raw.strip()
        if not line.startswith(label):
            continue
        for candidate in lines[index + 1:]:
            value = candidate.strip()
            if not value:
                continue
            if re.fullmatch(r"[A-Z][A-Z0-9_]*", value):  # header like GROK_SUPER
                continue
            if value.endswith(":"):  # continuation label
                continue
            if value.startswith(("http://", "https://", "==")):
                continue
            return value.split(" #")[0].strip()
        return None
    return None


def referenced_env(config: Path) -> set[str]:
    text = config.read_text(encoding="utf-8", errors="replace")
    return set(re.findall(r"os\.environ/([A-Za-z_][A-Za-z0-9_]*)", text))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True, type=Path)
    parser.add_argument("--out", type=Path, default=Path.home() / ".config" / "freellm" / "proxy.env")
    parser.add_argument("--launcher", type=Path, default=DEFAULT_LAUNCHER)
    parser.add_argument("--key-file", type=Path, default=DBPASSES)
    args = parser.parse_args()

    if not args.key_file.is_file():
        print(f"missing key file: {args.key_file}", file=sys.stderr)
        return 1

    lines = args.key_file.read_text(encoding="utf-8", errors="replace").splitlines()
    needed = referenced_env(args.config)
    mapping = parse_key_lines(args.launcher)

    resolved: dict[str, str] = {}
    for label, env_name in mapping:
        if env_name not in needed or env_name in resolved:
            continue
        value = resolve(label, lines)
        if value:
            resolved[env_name] = value

    missing = sorted(needed - set(resolved) - {"", "ollama", "local"})
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with args.out.open("w", encoding="utf-8") as handle:
        for name in sorted(resolved):
            value = resolved[name].replace("\n", "")
            handle.write(f"{name}={value}\n")
    os.chmod(args.out, 0o600)

    print(f"wrote {len(resolved)} vars to {args.out} (0600)")
    if missing:
        print(f"{len(missing)} referenced but unresolved: {', '.join(missing)}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())

# Free-first cleanup — 2026-11-27 (gx10-c9b9 proxy)

Everything below was verified against the live proxy on port 4000. No keys are stored in this repo:
every `api_key` in `litellm_config.yaml` is `os.environ/<NAME>`, and the launcher reads the values from
`~/dbpasses.txt`.

## 1. Launcher: annotated labels silently skipped keys (real outage)

`parse_key()` matched labels with awk `line == lbl` — exact equality. Several dbpasses labels carry a
trailing annotation:

```
BLUESMIND API KEY, BLUEMINDS-BETA
ANYAPI(https://api.anyapi.ai/v1 / https://docs.anyapi.ai/)
```

Those never matched, so the variable was never exported and **every deployment for that provider
answered 401 inside the proxy** while the same key worked fine in a direct curl. Fix: match on
`index(line, lbl) == 1` (line starts with the label), which still skips continuation labels, URLs and
uppercase-only headers when looking for the value line.

Verified with the live file: `BLUESMIND API KEY` → 51-char value, `MEGANOVA_API_KEY` → 25,
`ANYAPI` → 25, `ROUTEWAY_API_KEY` → 90 (previously unset / wrong value).

## 2. Launcher: trailing annotations inside the value

Values often end with `# free tier 20 rpm`. That text was exported verbatim into the key, so every URL
built from it was invalid. The value is now trimmed and truncated at the first ` #`.

## 3. Launcher: free-first default

`ALLOW_PAID_SPILLOVER` default changed `1 → 0`: free pools no longer silently fall through to paid
providers when the free ones exhaust dimensions. Set `ALLOW_PAID_SPILLOVER=1` explicitly to re-enable.

## 4. Launcher: generated config location

The generated no-spillover config was written to `/tmp/…`, which breaks LiteLLM's relative import of
`tools.litellm_smart_cooldown` (`ImportError: Could not import smart_cooldown`). It is now written
beside the repo config as `litellm_config.nospillover.generated.yaml`.

## 5. Launcher: health probe

`proxy_healthy()` probes `/health/liveliness` first and falls back to `/health`; the readiness probe
blocks while any upstream is degraded, which made a healthy proxy look dead (and vice versa).

## 6. Two provider keys under one brand label (OpenRouter)

OpenRouter ships a paid key (hard $ cap) and a $0-limit free key under the same `OPEN ROUTER API KEY`
prefix. Now parsed explicitly:

```
OPEN ROUTER API KEY (OPENROUTER)-->FREE KEY  → OPENROUTER_API_KEY
OPEN ROUTER API KEY (OPENROUTER)-->PAID KEY  → OPENROUTER_PAID_API_KEY
```

Free groups only name `:free` ids, so they go out on the $0 key.

## 7. Provider findings that shaped the config (all re-checked today)

| provider | result | in config |
|---|---|---|
| MegaNova (`api.meganova.ai/v1`) | free-tagged models answer 200; verified through the proxy | yes |
| AnyAPI (`api.anyapi.ai/v1`) | `:free` ids exist but 429 `free_tier_capacity` — shared global pool | opportunistic fallback |
| Requesty | key auths, chat 402 "organization balance too low" | no |
| Routeway | `/v1/models` 200, chat 402 "Insufficient balance … $0.000000" | no |
| SiliconFlow `.com` | 402 balance insufficient | no |
| Scaleway | auth 200, every chat 423 `model_locked` | no |
| Cohere | 429 trial key, 1000 calls/month (resets monthly) | no, auto re-added by `tools/cohere_monthly_recheck.py` |
| LLM7 | `balance_usd 0.00000000`, no free tier | no |
| GitHub Models | `models.inference.ai.azure.com` no longer resolves | removed |

## 8. Gemini 2.x

`gemini-2.5-flash` already returned 429 on the free tier and the 2.5 line is scheduled to shut down
2026-12-01, so those deployments were repointed at `gemini-3.5-flash-lite` / `gemini-3.1-flash-lite`,
both verified 200-with-content.

## 9. Tools added

- `tools/cohere_monthly_recheck.py` — probes the trial key monthly and re-adds the deployments when
  the 1000-call allowance resets.
- `tools/anyapi_capacity_probe.py` — samples AnyAPI's shared free pool and appends JSONL evidence.

## Not verified

`tests/` could not be run: this environment has no `pytest` (neither the project venv nor system
python), and installing it would modify a shared venv. Run `python -m pytest tests -q` where pytest is
available before relying on the launcher changes.

## 10. Running under systemd (self-healing)

`deploy/freellm-proxy.service` is a **user** unit; `deploy/install_systemd.sh` installs it,
frees port 4000, enables it and waits for liveliness.

- `ExecStartPre` #1 regenerates `litellm_config.runtime.yaml` (free-gateway merge), #2 renders
  `~/.config/freellm/proxy.env` (0600) from `~/dbpasses.txt` via `tools/export_env.py`, which
  reuses the launcher's own `parse_key` mapping — keys stay out of the repo and out of the unit.
- `ExecStart` sources that env file and `exec`s `.venv/bin/litellm --config …runtime.yaml --port 4000`.
- `Restart=always`, `RestartSec=5`, `StartLimitIntervalSec=0`, so a crash or a `kill -9` is
  recovered automatically; `loginctl enable-linger` keeps it alive without a login session.

Verified: `kill -9` on the MainPID → systemd restarted it (NRestarts incremented), liveliness 200
and `free-mode` 200 once the ~90 s cold start finished.

Manage with `systemctl --user status|restart|stop freellm-proxy`; logs via
`journalctl --user -u freellm-proxy -f`.

#!/usr/bin/env bash
# Install the FreeLLM proxy as a systemd *user* service on this machine.
#
#   bash deploy/install_systemd.sh            # install + enable + start
#   bash deploy/install_systemd.sh --uninstall
#
# Key handling: the unit never stores keys. At every start it re-renders
# ~/.config/freellm/proxy.env (mode 0600) from ~/dbpasses.txt via
# tools/export_env.py, and only the variables the config references are written.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNIT_SRC="$REPO_DIR/deploy/freellm-proxy.service"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
UNIT_DST="$UNIT_DIR/freellm-proxy.service"
PORT="${PORT:-4000}"

if [[ "${1:-}" == "--uninstall" ]]; then
  systemctl --user disable --now freellm-proxy.service 2>/dev/null || true
  rm -f "$UNIT_DST"
  systemctl --user daemon-reload
  echo "removed freellm-proxy.service"
  exit 0
fi

[[ -f "$UNIT_SRC" ]] || { echo "missing $UNIT_SRC" >&2; exit 1; }
[[ -x "$REPO_DIR/.venv/bin/litellm" ]] || {
  echo "no runtime at $REPO_DIR/.venv — run 'bash tools/start_litellm_proxy.sh' once first" >&2
  exit 1
}

mkdir -p "$UNIT_DIR"
install -m 0644 "$UNIT_SRC" "$UNIT_DST"

# Free the port so the unit can bind it.
pkill -f "[l]itellm --config" 2>/dev/null || true
sleep 2

systemctl --user daemon-reload
systemctl --user enable --now freellm-proxy.service

# Survive logout/reboot without an interactive session.
if command -v loginctl >/dev/null; then
  loginctl enable-linger "$USER" 2>/dev/null || \
    echo "note: 'loginctl enable-linger $USER' needs root; the unit still starts at login"
fi

echo "waiting for the proxy on :$PORT ..."
for _ in $(seq 1 40); do
  code="$(curl -s -o /dev/null -w '%{http_code}' -m 3 "http://127.0.0.1:${PORT}/health/liveliness" || true)"
  if [[ "$code" == "200" ]]; then
    echo "OK — liveliness 200"
    systemctl --user --no-pager status freellm-proxy.service | head -12
    exit 0
  fi
  sleep 3
done

echo "FAILED — last 30 log lines:" >&2
journalctl --user -u freellm-proxy.service -n 30 --no-pager >&2 || true
exit 1

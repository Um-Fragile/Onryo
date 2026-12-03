#!/bin/bash
# Minecraft service entrypoint - called by the Onryo service manager as
#   run.sh up     (service start)   run.sh down   (service stop)
# Translates settings.yaml (what the Onryo Settings editor edits) into the
# .env file docker compose reads, so editing settings really changes the server.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

SETTINGS="$SCRIPT_DIR/settings.yaml"

# yget KEY DEFAULT : value of a flat 'key: value' line (quotes + trailing
# comments stripped), or DEFAULT when missing/empty.
yget() {
  local v
  v="$(awk -v k="$1" '
    $0 ~ "^"k":" {
      sub("^[^:]*:[[:space:]]*", "")
      if ($0 ~ /^"/)      { sub(/^"/, ""); sub(/".*$/, "") }
      else if ($0 ~ /^\x27/) { sub(/^\x27/, ""); sub(/\x27.*$/, "") }
      else                { sub(/[[:space:]]+#.*$/, ""); sub(/[[:space:]]+$/, "") }
      print; exit
    }' "$SETTINGS" 2>/dev/null || true)"
  [[ -n "$v" ]] && echo "$v" || echo "$2"
}

# quote for a compose .env file: double quotes, escape \ " $
envq() { local s="$1"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//\$/\\\$}"; printf '"%s"' "$s"; }

# memory like 2G / 4096M -> MB (for the container limit)
to_mb() {
  local m="${1^^}"
  case "$m" in
    *G) echo $(( ${m%G} * 1024 )) ;;
    *M) echo "${m%M}" ;;
    *)  echo 2048 ;;
  esac
}

# Real YAML parsing (quotes, '' / \" escapes, comments) when PyYAML is available:
# the Onryo venv has it (backend/requirements.txt); fall back to the simple
# line parser above otherwise.
_yaml_python() {
  local py
  for py in "$SCRIPT_DIR/../../venv/bin/python" /opt/onryo/venv/bin/python python3; do
    if command -v "$py" >/dev/null 2>&1 && "$py" -c 'import yaml' 2>/dev/null; then echo "$py"; return 0; fi
  done
  return 1
}

_write_env_yaml() {
  "$1" - "$SETTINGS" <<'PYEOF'
import sys, yaml
try:
    d = yaml.safe_load(open(sys.argv[1])) or {}
    if not isinstance(d, dict):
        raise ValueError("settings.yaml must be a flat mapping")
except Exception as exc:
    sys.stderr.write(f"[minecraft] cannot parse settings.yaml: {exc}\n")
    sys.exit(3)

def get(k, default):
    v = d.get(k)
    return default if v is None or str(v).strip() == "" else str(v)

def q(v):                       # compose .env double-quoted value
    return '"' + v.replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$") + '"'

mem = get("memory", "2G").upper()
import re
if not re.fullmatch(r"\d+[GM]", mem):
    sys.stderr.write(f"[minecraft] invalid memory '{mem}', using 2G\n"); mem = "2G"
mb = int(mem[:-1]) * (1024 if mem.endswith("G") else 1)
out = [
    "# Generated from settings.yaml by run.sh - edit settings.yaml, not this file.",
    "MC_EULA=" + q(get("eula", "TRUE")),
    "MC_TYPE=" + q(get("type", "PAPER")),
    "MC_VERSION=" + q(get("version", "LATEST")),
    "MC_MEMORY=" + q(mem),
    f"MC_MEMORY_LIMIT={mb + 512}M",      # JVM heap + 512M headroom
    "MC_DIFFICULTY=" + q(get("difficulty", "normal")),
    "MC_MAX_PLAYERS=" + q(get("max_players", "20")),
    "MC_MOTD=" + q(get("motd", "Onryo Minecraft Server")),
    "MC_SEED=" + q(get("seed", "")),
    "MC_PORT=" + q(get("port", "25565")),
]
print("\n".join(out))
PYEOF
}

_write_env_simple() {
  local memory mb
  memory="$(yget memory 2G)"
  [[ "${memory^^}" =~ ^[0-9]+[GM]$ ]] || { echo "[minecraft] invalid memory '$memory', using 2G" >&2; memory=2G; }
  mb="$(to_mb "$memory")"
  {
    echo "# Generated from settings.yaml by run.sh - edit settings.yaml, not this file."
    echo "MC_EULA=$(envq "$(yget eula TRUE)")"
    echo "MC_TYPE=$(envq "$(yget type PAPER)")"
    echo "MC_VERSION=$(envq "$(yget version LATEST)")"
    echo "MC_MEMORY=$(envq "$memory")"
    echo "MC_MEMORY_LIMIT=$(( mb + 512 ))M"
    echo "MC_DIFFICULTY=$(envq "$(yget difficulty normal)")"
    echo "MC_MAX_PLAYERS=$(envq "$(yget max_players 20)")"
    echo "MC_MOTD=$(envq "$(yget motd "Onryo Minecraft Server")")"
    echo "MC_SEED=$(envq "$(yget seed "")")"
    echo "MC_PORT=$(envq "$(yget port 25565)")"
  }
}

write_env() {
  local py tmp
  tmp="$(mktemp .env.XXXXXX)"
  if py="$(_yaml_python)"; then
    _write_env_yaml "$py" > "$tmp" || { rm -f "$tmp"; echo "[minecraft] refusing to start with an unparsable settings.yaml" >&2; exit 3; }
  else
    _write_env_simple > "$tmp"
  fi
  mv -f "$tmp" .env
}

case "${1:-up}" in
  up)   write_env; docker compose up -d --remove-orphans ;;
  down) docker compose down ;;
  env)  write_env; cat .env ;;          # debugging aid: show what settings.yaml produces
  *)    docker compose "$@" ;;
esac

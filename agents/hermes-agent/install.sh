#!/usr/bin/env bash
set -euo pipefail

AGENT_HOME="${AGENT_HOME:-/opt/agent}"
HERMES_GIT_URL="${HERMES_GIT_URL:-https://github.com/NousResearch/hermes-agent.git}"
HERMES_SRC="${HERMES_SRC:-/opt/hermes/src}"
HERMES_VENV="${HERMES_VENV:-/opt/hermes/venv}"
HERMES_HOME="${HERMES_HOME:-/root/.hermes}"
HERMES_DEFAULTS_DIR="${HERMES_DEFAULTS_DIR:-/opt/agent/defaults/hermes}"
UV_BIN="${UV_BIN:-/usr/local/bin/uv}"

fail() {
  printf '[ERROR] %s\n' "$*" >&2
  exit 1
}

install_system_packages() {
  if command -v ffmpeg >/dev/null 2>&1; then
    return 0
  fi
  apt-get update
  apt-get install -y --no-install-recommends ffmpeg
  rm -rf /var/lib/apt/lists/*
}

install_ai_agent_switch() {
  local install_dir tmp_dir archive_path asset_url platform
  install_dir="/opt/ai-agent-switch/bin"
  tmp_dir="$(mktemp -d)"
  archive_path="${tmp_dir}/ai-agent-switch-linux-x64.tar.gz"
  asset_url="https://github.com/sealos-apps/ai-agent-switch/releases/latest/download/ai-agent-switch-linux-x64.tar.gz"
  platform="linux-x64"

  [[ "$(uname -m)" == "x86_64" ]] || fail "ai-agent-switch linux-x64 release requires x86_64"

  (
    set -euo pipefail
    trap 'rm -rf "$tmp_dir"' EXIT
    curl --connect-timeout 10 --max-time 120 --retry 2 --retry-delay 1 -fsSL "$asset_url" -o "$archive_path"
    mkdir -p "$install_dir"
    tar -xzf "$archive_path" -C "$tmp_dir"
    cp "${tmp_dir}/ai-agent-switch-${platform}/ai-agent-switch" "${install_dir}/ai-agent-switch"
    cp "${tmp_dir}/ai-agent-switch-${platform}/as" "${install_dir}/as"
    chmod 0755 "${install_dir}/ai-agent-switch" "${install_dir}/as"
    ln -sf "${install_dir}/ai-agent-switch" /usr/local/bin/ai-agent-switch
    ai-agent-switch --version >/dev/null 2>&1
  ) || fail "ai-agent-switch was not installed"
}

resolve_pm_target() {
  case "$(uname -m)" in
    x86_64|amd64)
      printf 'linux-x64\n'
      ;;
    aarch64|arm64)
      printf 'linux-arm64\n'
      ;;
    *)
      fail "unsupported architecture for hermes bootstrap Python: $(uname -m)"
      ;;
  esac
}

bootstrap_pm_python() {
  local hermes_src="$1" boot_dir="$2" target lock_info py_url py_sha256 archive
  target="$(resolve_pm_target)"
  lock_info="$(
    /usr/bin/python3 - "${hermes_src}/pm/lock.json" "$target" <<'PY'
import json
import sys
from pathlib import Path

lock_path = Path(sys.argv[1])
target = sys.argv[2]
data = json.loads(lock_path.read_text(encoding="utf-8"))
artifact = data.get("packages", {}).get("python", {}).get("artifacts", {}).get(target)
if not isinstance(artifact, dict) or not artifact.get("url") or not artifact.get("sha256"):
    raise SystemExit(f"missing python artifact for {target} in {lock_path}")
print(f"{artifact['url']}\t{artifact['sha256']}")
PY
  )" || fail "failed to read bootstrap Python entry from pm/lock.json"
  IFS=$'\t' read -r py_url py_sha256 <<<"$lock_info"
  [[ -n "$py_url" && -n "$py_sha256" ]] || fail "incomplete python artifact metadata in pm/lock.json"

  mkdir -p "$boot_dir"
  archive="${boot_dir}/python.tar.gz"
  curl --connect-timeout 10 --max-time 300 --retry 3 --retry-delay 2 -fsSL "$py_url" -o "$archive"
  printf '%s  %s\n' "$py_sha256" "$archive" | sha256sum -c - >/dev/null \
    || fail "bootstrap Python sha256 mismatch for ${py_url}"
  tar -xzf "$archive" -C "$boot_dir" --strip-components=1
  rm -f "$archive"
  [[ -x "${boot_dir}/bin/python3" ]] || fail "bootstrap Python binary missing in ${boot_dir}"
  "${boot_dir}/bin/python3" --version >/dev/null || fail "bootstrap Python failed to execute"
}

install_hermes() {
  rm -rf "$HERMES_SRC" "$HERMES_VENV"
  mkdir -p "$(dirname "$HERMES_SRC")" "$HERMES_HOME"
  git clone --depth 1 "$HERMES_GIT_URL" "$HERMES_SRC"

  export HERMES_RUNTIME_DIR="${HERMES_RUNTIME_DIR:-/opt/hermes/tools}"
  (
    local boot_dir boot_py py314 tmp_cache
    boot_dir="$(mktemp -d)"
    tmp_cache="$(mktemp -d)"
    trap 'rm -rf "$boot_dir" "$tmp_cache"' EXIT
    bootstrap_pm_python "$HERMES_SRC" "$boot_dir"
    boot_py="${boot_dir}/bin/python3"

    cd "$HERMES_SRC"
    "$boot_py" -c 'from pm import ensure; ensure("uv", explicit=True); ensure("python", explicit=True)'
    py314="$("$boot_py" -c 'from pm import installed_package; print(installed_package("python").binary)')"
    "$boot_py" -m pm.build_env \
      --source "$HERMES_SRC" \
      --python "$py314" \
      --cache "$tmp_cache" \
      --out "$HERMES_VENV" \
      --extra all \
      --record-selection
  )

  [[ -x "${HERMES_VENV}/bin/hermes" ]] || fail "hermes was not installed"
  "${HERMES_VENV}/bin/python" -c '
import sys
assert sys.version_info >= (3, 14), f"expected Python >= 3.14, got {sys.version}"
import ruamel.yaml, openai, httpx, aiohttp, pydantic, hermes_cli.gateway, gateway.platforms.api_server
' || fail "hermes Python 3.14 runtime dependency check failed"
  "${HERMES_VENV}/bin/hermes" --version >/dev/null || fail "hermes --version failed"
}

write_default_config() {
  mkdir -p "$HERMES_DEFAULTS_DIR" "$HERMES_HOME"

  cat >"${HERMES_DEFAULTS_DIR}/config.yaml" <<'EOF'
model:
  default: gpt-5.4
  provider: auto
display:
  skin: default
terminal:
  backend: local
EOF

  cat >"${HERMES_DEFAULTS_DIR}/.env" <<'EOF'
API_SERVER_ENABLED=true
API_SERVER_HOST=0.0.0.0
EOF

  install -m 0644 "${HERMES_DEFAULTS_DIR}/config.yaml" "${HERMES_HOME}/config.yaml"
  install -m 0600 "${HERMES_DEFAULTS_DIR}/.env" "${HERMES_HOME}/.env"
}

write_start_script() {
  mkdir -p "${AGENT_HOME}/bin"

  cat >"${AGENT_HOME}/bin/start" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

export HERMES_HOME="${HERMES_HOME:-${AGENT_DATA_DIR:-/root/.hermes}}"
export HERMES_VENV="${HERMES_VENV:-/opt/hermes/venv}"
export HERMES_DEFAULT_CONFIG_FILE="${HERMES_DEFAULT_CONFIG_FILE:-/opt/agent/defaults/hermes/config.yaml}"
export HERMES_DEFAULT_ENV_FILE="${HERMES_DEFAULT_ENV_FILE:-/opt/agent/defaults/hermes/.env}"
export PATH="${HERMES_VENV}/bin:${PATH}"
export API_SERVER_ENABLED="${API_SERVER_ENABLED:-true}"
export API_SERVER_HOST="${API_SERVER_HOST:-0.0.0.0}"
export API_SERVER_PORT="${API_SERVER_PORT:-${AGENT_PORT:-8642}}"
export HERMES_GATEWAY_NO_SUPERVISE=1

mkdir -p "$HERMES_HOME" "${AGENT_WORKSPACE:-/workspace}"

if [[ ! -f "${HERMES_HOME}/config.yaml" ]]; then
  install -m 0644 "$HERMES_DEFAULT_CONFIG_FILE" "${HERMES_HOME}/config.yaml"
fi

if [[ ! -f "${HERMES_HOME}/.env" ]]; then
  install -m 0600 "$HERMES_DEFAULT_ENV_FILE" "${HERMES_HOME}/.env"
fi

configure_sealos_gateway_provider() {
  "${HERMES_VENV}/bin/python" - <<'PY'
import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path
from tempfile import NamedTemporaryFile
from ruamel.yaml import YAML
from ruamel.yaml.error import YAMLError

hermes_home = Path(os.environ.get("HERMES_HOME", "/root/.hermes"))
config_path = hermes_home / "config.yaml"
base_url = os.environ.get("OPENAI_BASE_URL", "").strip().rstrip("/")
api_key = os.environ.get("OPENAI_API_KEY", "").strip()

yaml = YAML()
yaml.preserve_quotes = True
try:
    data = yaml.load(config_path.read_text(encoding="utf-8")) if config_path.exists() else {}
except YAMLError as exc:
    mark = getattr(exc, "problem_mark", None)
    location = f":{mark.line + 1}:{mark.column + 1}" if mark is not None else ""
    sys.exit(f"[ERROR] Invalid YAML in {config_path}{location} ({type(exc).__name__})")
if not isinstance(data, dict):
    data = {}

def save_config():
    with NamedTemporaryFile("w", dir=hermes_home, encoding="utf-8", delete=False) as fh:
        yaml.dump(data, fh)
    os.replace(fh.name, config_path)

model_cfg = data.get("model")
providers = data.get("providers")
if not base_url or not api_key:
    managed = isinstance(model_cfg, dict) and model_cfg.get("provider") == "sealos-ai-gateway"
    registered = isinstance(providers, dict) and "sealos-ai-gateway" in providers
    if managed:
        del model_cfg["provider"]
        model_cfg.pop("default", None)
    if registered:
        del providers["sealos-ai-gateway"]
    if managed or registered:
        save_config()
    sys.exit(0)

if not isinstance(model_cfg, dict):
    model_cfg = {}
    data["model"] = model_cfg
current_provider = str(model_cfg.get("provider") or "").strip()
if current_provider not in ("", "auto", "sealos-ai-gateway"):
    # Preserve explicit provider choices such as ai-agent-switch (e.g. aiproxy).
    sys.exit(0)

req = urllib.request.Request(
    f"{base_url}/models",
    headers={"Authorization": f"Bearer {api_key}"},
)
try:
    with urllib.request.urlopen(req, timeout=8) as resp:
        if resp.status < 200 or resp.status >= 300:
            print(f"[ERROR] Sealos AI Gateway /models returned HTTP {resp.status}", file=sys.stderr)
            sys.exit(1)
        payload = json.loads(resp.read().decode("utf-8"))
except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, OSError) as exc:
    print(f"[ERROR] Failed to query Sealos AI Gateway /models: {exc}", file=sys.stderr)
    sys.exit(1)

if not isinstance(payload, dict):
    print("[ERROR] Sealos AI Gateway /models returned non-object JSON payload", file=sys.stderr)
    sys.exit(1)

seen = set()
models = []
for item in payload.get("data") or []:
    if isinstance(item, dict):
        mid = str(item.get("id") or "").strip()
        if mid and mid not in seen:
            seen.add(mid)
            models.append(mid)

if not models:
    print("[ERROR] Sealos AI Gateway /models returned no models", file=sys.stderr)
    sys.exit(1)

preferred = ("deepseek-v4-pro", "glm-5.1", "kimi-k2.6", "deepseek-chat", "gpt-5.4", "gpt-4o")
existing_default = str(model_cfg.get("default") or "").strip()
preserve_existing = (
    existing_default in seen
    and (current_provider == "sealos-ai-gateway" or existing_default != "gpt-5.4")
)
if preserve_existing:
    selected = existing_default
else:
    selected = next((m for m in preferred if m in seen), models[0])

if not isinstance(providers, dict):
    providers = {}
    data["providers"] = providers

providers["sealos-ai-gateway"] = {
    "name": "Sealos AI Gateway",
    "base_url": base_url,
    "key_env": "OPENAI_API_KEY",
    "transport": "openai_chat",
    "default_model": selected,
    "models": models,
}
model_cfg["provider"] = "sealos-ai-gateway"
model_cfg["default"] = selected

save_config()
print(f"[INFO] Configured Sealos AI Gateway provider ({len(models)} models, default={selected})")
PY
}

if [[ "$#" -eq 0 ]]; then
  : "${API_SERVER_KEY:?API_SERVER_KEY is required}"
  if [[ "${#API_SERVER_KEY}" -lt 16 ]]; then
    echo "[ERROR] API_SERVER_KEY must be at least 16 characters" >&2
    exit 1
  fi
  configure_sealos_gateway_provider
  exec hermes gateway run
fi

case "$1" in
  hermes|ai-agent-switch|python|python3|bash|sh)
    exec "$@"
    ;;
  *)
    exec hermes "$@"
    ;;
esac
EOF

  chmod +x "${AGENT_HOME}/bin/start"
}

install_agent() {
  install_system_packages
  install_ai_agent_switch
  install_hermes
  write_default_config
  write_start_script
}

main() {
  case "${1:-install}" in
    install)
      install_agent
      ;;
    *)
      fail "unknown install command: $1"
      ;;
  esac
}

main "$@"

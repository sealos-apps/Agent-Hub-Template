#!/usr/bin/env bash
set -euo pipefail

AGENT_HOME="${AGENT_HOME:-/opt/agent}"
DSH_HOME="${DSH_HOME:-/root/.dsh}"
AGENT_WORKSPACE="${AGENT_WORKSPACE:-/workspace}"
NODE_MAJOR="${NODE_MAJOR:-24}"
DSH_PACKAGE="${DSH_PACKAGE:-@deepseek-ai/dsh}"
DSH_VERSION="${DSH_VERSION:-latest}"

fail() {
  printf '[ERROR] %s\n' "$*" >&2
  exit 1
}

install_node_24() {
  curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | bash -
  apt-get install -y --no-install-recommends nodejs
  rm -rf /var/lib/apt/lists/*
  local version
  version="$(node -v)"
  [[ "$version" == v24.* ]] || fail "expected Node 24.x, got ${version}"
}

install_dsh() {
  npm install -g "${DSH_PACKAGE}@${DSH_VERSION}"
  npm install --prefix "$AGENT_HOME" --no-save --no-package-lock yaml@2
  npm cache clean --force
  command -v dsh >/dev/null 2>&1 || fail "dsh was not installed"
  dsh --version >/dev/null 2>&1 || fail "dsh --version failed"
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

write_start_script() {
  mkdir -p "${AGENT_HOME}/bin" "$DSH_HOME" "$AGENT_WORKSPACE"

  cat >"${AGENT_HOME}/bin/start" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

export DSH_HOME="${DSH_HOME:-${AGENT_DATA_DIR:-/root/.dsh}}"
export AGENT_WORKSPACE="${AGENT_WORKSPACE:-/workspace}"
export AGENT_PORT="${AGENT_PORT:-3080}"
export PATH="/opt/agent/bin:/usr/local/bin:${PATH}"

mkdir -p "$DSH_HOME" "$AGENT_WORKSPACE"

# Bridge Agent Hub env vars into standard OpenAI gateway env vars if not already set.
if [[ -z "${OPENAI_API_KEY:-}" && -n "${AGENT_MODEL_APIKEY:-}" ]]; then
  export OPENAI_API_KEY="$AGENT_MODEL_APIKEY"
fi
if [[ -z "${OPENAI_BASE_URL:-}" && -n "${AGENT_MODEL_BASEURL:-}" ]]; then
  export OPENAI_BASE_URL="$AGENT_MODEL_BASEURL"
fi

configure_gateway_provider() {
  node <<'NODE'
const fs = require("node:fs");
const path = require("node:path");
const YAML = require(path.join(process.env.AGENT_HOME, "node_modules", "yaml"));

const dshHome = process.env.DSH_HOME || "/root/.dsh";
const baseURL = (process.env.OPENAI_BASE_URL || "").trim().replace(/\/+$/, "");
const apiKey = (process.env.OPENAI_API_KEY || "").trim();
const explicitDefault = (process.env.DSH_DEFAULT_MODEL || process.env.AGENT_MODEL || "").trim();
const patchPath = path.join(dshHome, "profiles", "web", "cordis.patch.yml");

const gateway = "sealos-ai-gateway";
const patch = YAML.parseDocument(fs.existsSync(patchPath) ? fs.readFileSync(patchPath, "utf8") : "");
if (patch.errors.length) {
  const error = patch.errors[0];
  const position = error.linePos?.[0];
  const location = position ? `:${position.line}:${position.col}` : "";
  console.error(`[ERROR] Invalid YAML in ${patchPath}${location} (${error.code})`);
  process.exit(1);
}
if (patch.contents === null) patch.contents = patch.createNode([]);
if (!YAML.isSeq(patch.contents)) throw new Error(`Expected a YAML sequence in ${patchPath}`);

function findPlugins(id) {
  return patch.contents.items.filter((item) => YAML.isMap(item) && item.get("id") === id);
}

function findConfiguredPlugin(id) {
  return findPlugins(id).findLast((plugin) => plugin.has("config"));
}

function ensurePlugin(id) {
  let plugin = findConfiguredPlugin(id);
  if (!plugin) {
    plugin = patch.createNode({ id });
    patch.add(plugin);
  }
  return plugin;
}

function removeEmptyPlugin(plugin) {
  if (plugin.items.length === 2 && plugin.get("config").items.length === 0) {
    patch.delete(patch.contents.items.indexOf(plugin));
  }
}

function savePatch() {
  fs.mkdirSync(path.dirname(patchPath), { recursive: true });
  const tmpPatchPath = `${patchPath}.tmp`;
  fs.writeFileSync(tmpPatchPath, String(patch), { mode: 0o600 });
  fs.renameSync(tmpPatchPath, patchPath);
}

if (!baseURL || !apiKey) {
  let changed = false;
  for (const llm of findPlugins("llm-pi-ai")) {
    const providers = llm.getIn(["config", "providers"]);
    if (!providers?.delete(gateway)) continue;
    changed = true;
    if (!providers.items.length) {
      llm.deleteIn(["config", "providers"]);
      removeEmptyPlugin(llm);
    }
  }
  for (const defaults of findPlugins("agent-default-model")) {
    if (defaults.getIn(["config", "provider"]) !== gateway) continue;
    defaults.deleteIn(["config", "provider"]);
    defaults.deleteIn(["config", "model"]);
    removeEmptyPlugin(defaults);
    changed = true;
  }
  if (changed) savePatch();
  process.exit(0);
}

const defaults = findConfiguredPlugin("agent-default-model");
const existingProvider = defaults?.getIn(["config", "provider"]);
const existingModel = defaults?.getIn(["config", "model"]);
if (existingProvider && existingProvider !== gateway) process.exit(0);

const preferredOrder = [
  "deepseek-v4-pro",
  "deepseek-v4-flash",
  "deepseek-v4.1-flash",
  "deepseek-v3.2",
  "deepseek-chat",
  "deepseek-reasoner",
];

(async () => {
  try {
    const res = await fetch(`${baseURL}/models`, {
      headers: { Authorization: `Bearer ${apiKey}` },
      signal: AbortSignal.timeout(8000),
    });
    if (!res.ok) {
      console.error(`[ERROR] Sealos AI Gateway /models returned HTTP ${res.status}`);
      process.exit(1);
    }
    const body = await res.json();
    if (!body || typeof body !== "object" || Array.isArray(body)) {
      console.error("[ERROR] Sealos AI Gateway /models returned non-object JSON payload");
      process.exit(1);
    }
    const seen = new Set();
    const models = [];
    for (const item of Array.isArray(body.data) ? body.data : []) {
      const id = typeof item?.id === "string" ? item.id.trim() : "";
      if (!id || seen.has(id)) continue;
      seen.add(id);
      models.push(id);
    }
    if (models.length === 0) {
      console.error("[ERROR] Sealos AI Gateway /models returned no models");
      process.exit(1);
    }

    let defaultModel = "";
    if (explicitDefault && seen.has(explicitDefault)) {
      defaultModel = explicitDefault;
    } else if (existingModel && seen.has(existingModel)) {
      defaultModel = existingModel;
    } else {
      for (const candidate of preferredOrder) {
        if (seen.has(candidate)) {
          defaultModel = candidate;
          break;
        }
      }
    }
    if (!defaultModel) {
      defaultModel = models.find((id) => id.toLowerCase().includes("deepseek")) || models[0];
    }

    ensurePlugin("llm-pi-ai").setIn(["config", "providers", gateway], patch.createNode({
      displayName: "Sealos AI Gateway",
      apiKeyEnv: "OPENAI_API_KEY",
      api: "openai-completions",
      baseURL,
      models: models.map((id) => ({ id })),
    }));
    const selection = ensurePlugin("agent-default-model");
    selection.setIn(["config", "provider"], gateway);
    selection.setIn(["config", "model"], defaultModel);
    savePatch();
    console.log(
      `[INFO] Configured Sealos AI Gateway provider (${models.length} models, default=${defaultModel})`,
    );
  } catch (err) {
    const msg = err && err.message ? err.message : String(err);
    console.error(`[ERROR] Failed to configure Sealos AI Gateway: ${msg}`);
    process.exit(1);
  }
})();
NODE
}

resolve_bind_host() {
  if [[ -n "${DSH_WEB_HOST:-}" ]]; then
    printf '%s\n' "$DSH_WEB_HOST"
    return 0
  fi
  local host_ip
  host_ip="$(hostname -i 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $i != "127.0.0.1") { print $i; exit }}')"
  if [[ -n "$host_ip" ]]; then
    printf '%s\n' "$host_ip"
    return 0
  fi
  printf '127.0.0.1\n'
}

if [[ "$#" -eq 0 ]]; then
  configure_gateway_provider
  bind_host="$(resolve_bind_host)"
  args=(web --no-open --host "$bind_host" --port "$AGENT_PORT")
  if [[ -n "${SANDBOX_PUBLIC_HOST:-}" ]]; then
    args+=(--public-url "https://${SANDBOX_PUBLIC_HOST}" --trusted-host "${SANDBOX_PUBLIC_HOST}")
  fi
  exec dsh "${args[@]}"
fi

case "$1" in
  dsh|ai-agent-switch|node|npm|bash|sh)
    exec "$@"
    ;;
  *)
    exec dsh "$@"
    ;;
esac
EOF

  chmod +x "${AGENT_HOME}/bin/start"
}

install_agent() {
  install_node_24
  install_dsh
  install_ai_agent_switch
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

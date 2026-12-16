#!/usr/bin/env bash
set -euo pipefail

AGENT_HOME="${AGENT_HOME:-/opt/agent}"
NODE_MAJOR="${NODE_MAJOR:-24}"
OPENCLAW_STATE_DIR="${OPENCLAW_STATE_DIR:-/root/.openclaw}"
OPENCLAW_CONFIG_PATH="${OPENCLAW_CONFIG_PATH:-${OPENCLAW_STATE_DIR}/openclaw.json}"
OPENCLAW_WORKSPACE="${OPENCLAW_WORKSPACE:-/workspace}"
OPENCLAW_DEFAULTS_DIR="${OPENCLAW_DEFAULTS_DIR:-/opt/agent/defaults/openclaw}"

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
  node -e '
    const [major, minor] = process.versions.node.split(".").map(Number);
    if (major !== 24 || minor < 16) {
      console.error(`expected Node >=24.16.0 <25, got ${process.versions.node}`);
      process.exit(1);
    }
  ' || fail "Node ${version} does not satisfy OpenClaw >=24.16.0 <25"
}

install_openclaw() {
  npm install -g openclaw@latest
  npm cache clean --force
  command -v openclaw >/dev/null 2>&1 || fail "openclaw was not installed"
  openclaw --version >/dev/null 2>&1 || fail "openclaw --version failed"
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

write_default_config() {
  mkdir -p "$OPENCLAW_DEFAULTS_DIR" "$OPENCLAW_STATE_DIR" "$OPENCLAW_WORKSPACE"

  cat >"${OPENCLAW_DEFAULTS_DIR}/openclaw.json" <<EOF
{
  "gateway": {
    "mode": "local",
    "bind": "lan",
    "port": 18789,
    "auth": {
      "mode": "token"
    },
    "trustedProxies": [
      "10.0.0.0/8",
      "172.16.0.0/12",
      "192.168.0.0/16",
      "100.64.0.0/10",
      "127.0.0.1/32",
      "::1/128",
      "fc00::/7"
    ],
    "controlUi": {
      "enabled": true,
      "allowedOrigins": ["*"]
    }
  },
  "agents": {
    "defaults": {
      "workspace": "${OPENCLAW_WORKSPACE}",
      "model": {
        "primary": "openai/gpt-5.4"
      }
    }
  },
  "plugins": {
    "entries": {
      "acpx": {
        "enabled": false
      },
      "bonjour": {
        "enabled": false
      },
      "browser": {
        "enabled": false
      }
    }
  }
}
EOF

  install -m 0644 "${OPENCLAW_DEFAULTS_DIR}/openclaw.json" "$OPENCLAW_CONFIG_PATH"
}

write_start_script() {
  mkdir -p "${AGENT_HOME}/bin"

  cat >"${AGENT_HOME}/bin/start" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

export OPENCLAW_STATE_DIR="${OPENCLAW_STATE_DIR:-${AGENT_DATA_DIR:-/root/.openclaw}}"
export OPENCLAW_CONFIG_PATH="${OPENCLAW_CONFIG_PATH:-${OPENCLAW_STATE_DIR}/openclaw.json}"
export OPENCLAW_WORKSPACE="${OPENCLAW_WORKSPACE:-${AGENT_WORKSPACE:-/workspace}}"
export OPENCLAW_DEFAULT_CONFIG_FILE="${OPENCLAW_DEFAULT_CONFIG_FILE:-/opt/agent/defaults/openclaw/openclaw.json}"
export PATH="/usr/local/bin:${PATH}"

mkdir -p "$OPENCLAW_STATE_DIR" "$OPENCLAW_WORKSPACE"

if [[ ! -f "$OPENCLAW_CONFIG_PATH" ]]; then
  install -m 0644 "$OPENCLAW_DEFAULT_CONFIG_FILE" "$OPENCLAW_CONFIG_PATH"
fi

if [[ "$#" -eq 0 ]]; then
  : "${OPENCLAW_GATEWAY_TOKEN:?OPENCLAW_GATEWAY_TOKEN is required}"
  export OPENCLAW_GATEWAY_PORT="${OPENCLAW_GATEWAY_PORT:-${AGENT_PORT:-18789}}"
  umask 077
  node <<'NODE'
const fs = require("fs");
const path = require("path");

function isPlainObject(value) {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function readJson(file) {
  const raw = fs.readFileSync(file, "utf8");
  try {
    return JSON.parse(raw);
  } catch (error) {
    throw new Error(`Invalid JSON in ${file} (${error.name})`);
  }
}

function writeJson(file, data) {
  const tmpPath = `${file}.tmp`;
  fs.writeFileSync(tmpPath, `${JSON.stringify(data, null, 2)}\n`, { mode: 0o600 });
  fs.renameSync(tmpPath, file);
}

async function configure() {
  const stateDir = process.env.OPENCLAW_STATE_DIR;
  const configPath = process.env.OPENCLAW_CONFIG_PATH;
  const token = process.env.OPENCLAW_GATEWAY_TOKEN;
  const rawPort = (process.env.OPENCLAW_GATEWAY_PORT || "18789").trim();
  const parsedPort = Number.parseInt(rawPort, 10);
  if (!Number.isInteger(parsedPort) || String(parsedPort) !== rawPort || parsedPort < 1 || parsedPort > 65535) {
    console.error(`[ERROR] Invalid OpenClaw gateway port: ${rawPort}`);
    process.exit(1);
  }

  const config = readJson(configPath);
  config.gateway = isPlainObject(config.gateway) ? config.gateway : {};
  config.gateway.port = parsedPort;
  config.gateway.auth = isPlainObject(config.gateway.auth) ? config.gateway.auth : {};
  config.gateway.auth.mode = "token";
  config.gateway.auth.token = token;
  if (!Array.isArray(config.gateway.trustedProxies) || config.gateway.trustedProxies.length === 0) {
    config.gateway.trustedProxies = [
      "10.0.0.0/8",
      "172.16.0.0/12",
      "192.168.0.0/16",
      "100.64.0.0/10",
      "127.0.0.1/32",
      "::1/128",
      "fc00::/7",
    ];
  }
  config.gateway.controlUi = isPlainObject(config.gateway.controlUi) ? config.gateway.controlUi : {};
  if (!Array.isArray(config.gateway.controlUi.allowedOrigins) || config.gateway.controlUi.allowedOrigins.length === 0) {
    config.gateway.controlUi.allowedOrigins = ["*"];
  }
  delete config.gateway.controlUi.dangerouslyDisableDeviceAuth;

  const baseUrl = (process.env.OPENAI_BASE_URL || "").trim().replace(/\/+$/, "");
  const apiKey = (process.env.OPENAI_API_KEY || "").trim();
  const model = config.agents?.defaults?.model;
  const primary = typeof model === "string" ? model : model?.primary;
  const currentPrimary = typeof primary === "string" ? primary.trim() : "";
  const sealosOwned =
    !currentPrimary ||
    currentPrimary === "openai/gpt-5.4" ||
    currentPrimary.startsWith("sealos-ai-gateway/");

  if (!baseUrl || !apiKey) {
    delete config.models?.providers?.["sealos-ai-gateway"];
    for (const file of fs.globSync("agents/*/agent/models.json", { cwd: stateDir })) {
      const modelsPath = path.join(stateDir, file);
      const catalog = readJson(modelsPath);
      if (catalog.providers?.["sealos-ai-gateway"] === undefined) continue;
      delete catalog.providers["sealos-ai-gateway"];
      writeJson(modelsPath, catalog);
    }
    if (currentPrimary.startsWith("sealos-ai-gateway/")) {
      if (typeof model === "string") delete config.agents.defaults.model;
      else delete model.primary;
    }
  } else if (sealosOwned) {
    let payload;
    try {
      const response = await fetch(`${baseUrl}/models`, {
        headers: { Authorization: `Bearer ${apiKey}` },
        signal: AbortSignal.timeout(8000),
      });
      if (!response.ok) {
        console.error(`[ERROR] Sealos AI Gateway /models returned HTTP ${response.status}`);
        process.exit(1);
      }
      payload = await response.json();
    } catch (err) {
      console.error(`[ERROR] Failed to query Sealos AI Gateway /models: ${err?.message || err}`);
      process.exit(1);
    }

    if (!isPlainObject(payload)) {
      console.error("[ERROR] Sealos AI Gateway /models returned non-object JSON payload");
      process.exit(1);
    }

    const seen = new Set();
    const models = [];
    for (const item of Array.isArray(payload.data) ? payload.data : []) {
      if (isPlainObject(item) && typeof item.id === "string") {
        const id = item.id.trim();
        if (id && !seen.has(id)) {
          seen.add(id);
          models.push(id);
        }
      }
    }

    if (models.length === 0) {
      console.error("[ERROR] Sealos AI Gateway /models returned no models");
      process.exit(1);
    }

    const preferred = ["deepseek-v4-pro", "glm-5.1", "kimi-k2.6", "deepseek-chat", "gpt-5.4", "gpt-4o"];
    const existingModel = currentPrimary.startsWith("sealos-ai-gateway/")
      ? currentPrimary.slice("sealos-ai-gateway/".length)
      : "";
    const selected =
      existingModel && seen.has(existingModel)
        ? existingModel
        : preferred.find((candidate) => seen.has(candidate)) || models[0];

    config.models = isPlainObject(config.models) ? config.models : {};
    config.models.mode = config.models.mode || "merge";
    config.models.providers = isPlainObject(config.models.providers) ? config.models.providers : {};
    config.models.providers["sealos-ai-gateway"] = {
      baseUrl,
      apiKey: { source: "env", provider: "default", id: "OPENAI_API_KEY" },
      api: "openai-completions",
      models: models.map((id) => ({ id, name: id })),
    };

    config.agents = isPlainObject(config.agents) ? config.agents : {};
    config.agents.defaults = isPlainObject(config.agents.defaults) ? config.agents.defaults : {};
    config.agents.defaults.model = isPlainObject(config.agents.defaults.model)
      ? config.agents.defaults.model
      : {};
    config.agents.defaults.model.primary = `sealos-ai-gateway/${selected}`;
    console.log(`[INFO] Configured Sealos AI Gateway provider (${models.length} models, primary=sealos-ai-gateway/${selected})`);
  }

  const envEntries = [`OPENCLAW_GATEWAY_TOKEN=${token.replace(/[\r\n]/g, "")}`];
  if (apiKey) {
    envEntries.push(`OPENAI_API_KEY=${apiKey.replace(/[\r\n]/g, "")}`);
  }
  if (baseUrl) {
    envEntries.push(`OPENAI_BASE_URL=${baseUrl.replace(/[\r\n]/g, "")}`);
  }
  const envPath = path.join(stateDir, ".env");
  const envTmp = `${envPath}.tmp`;
  fs.writeFileSync(envTmp, `${envEntries.join("\n")}\n`, { mode: 0o600 });
  fs.renameSync(envTmp, envPath);

  writeJson(configPath, config);
}

configure().catch((err) => {
  console.error(`[ERROR] Failed to prepare OpenClaw runtime config: ${err?.message || err}`);
  process.exit(1);
});
NODE
  exec env OPENCLAW_NO_RESPAWN=1 openclaw gateway run --port "$OPENCLAW_GATEWAY_PORT"
fi

case "$1" in
  openclaw|ai-agent-switch|node|npm|bash|sh)
    exec "$@"
    ;;
  *)
    exec openclaw "$@"
    ;;
esac
EOF

  chmod +x "${AGENT_HOME}/bin/start"
}

install_agent() {
  install_node_24
  install_openclaw
  install_ai_agent_switch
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

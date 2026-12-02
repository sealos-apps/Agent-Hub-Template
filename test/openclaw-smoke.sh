#!/usr/bin/env bash
set -euo pipefail

IMAGE="${IMAGE:-agent-hub/openclaw:local}"
CONTAINER="${CONTAINER:-openclaw-smoke-$RANDOM}"
DEVBOX_CONTAINER="${DEVBOX_CONTAINER:-openclaw-devbox-smoke-$RANDOM}"
HOST_PORT="${HOST_PORT:-28789}"
DEVBOX_HOST_PORT="${DEVBOX_HOST_PORT:-29789}"
MOCK_PORT="${MOCK_PORT:-29882}"
MOCK_PID=""
MOCK_LOG=""
DOCKER_PLATFORM="${DOCKER_PLATFORM:-linux/amd64}"
OPENCLAW_GATEWAY_TOKEN="${OPENCLAW_GATEWAY_TOKEN:-sk-openclaw-smoke-local-token}"
AGENT_BASE_IMAGE="${AGENT_BASE_IMAGE:-ghcr.io/sealos-apps/agent-devbox-base}"

fail() {
  printf '[ERROR] %s\n' "$*" >&2
  exit 1
}

rewrite_proxy_for_docker() {
  local value="${1:-}"
  value="${value//127.0.0.1/host.docker.internal}"
  value="${value//localhost/host.docker.internal}"
  printf '%s' "$value"
}

append_no_proxy_host() {
  local value="${1:-}"
  if [[ -z "$value" ]]; then
    printf 'host.docker.internal'
    return
  fi

  case ",${value}," in
    *,host.docker.internal,*)
      printf '%s' "$value"
      ;;
    *)
      printf '%s,%s' "$value" "host.docker.internal"
      ;;
  esac
}

docker_proxy_args=()
docker_proxy_env=()
for key in http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY no_proxy NO_PROXY; do
  if [[ -n "${!key:-}" ]]; then
    value="${!key}"
    if [[ "$key" == "no_proxy" || "$key" == "NO_PROXY" ]]; then
      value="$(append_no_proxy_host "$value")"
    else
      value="$(rewrite_proxy_for_docker "$value")"
    fi
    docker_proxy_args+=(--build-arg "${key}=${value}")
    docker_proxy_env+=(-e "${key}=${value}")
  fi
done

cleanup() {
  docker rm -f "$CONTAINER" "$DEVBOX_CONTAINER" >/dev/null 2>&1 || true
  if [[ -n "${MOCK_PID:-}" ]]; then
    kill "$MOCK_PID" >/dev/null 2>&1 || true
  fi
  if [[ -n "${MOCK_LOG:-}" ]]; then
    rm -f "$MOCK_LOG" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

printf '==> building %s (%s)\n' "$IMAGE" "$DOCKER_PLATFORM"
docker build \
  --platform "$DOCKER_PLATFORM" \
  --add-host host.docker.internal:host-gateway \
  --build-arg "AGENT_BASE_IMAGE=${AGENT_BASE_IMAGE}" \
  "${docker_proxy_args[@]+"${docker_proxy_args[@]}"}" \
  -f agents/openclaw/Dockerfile \
  -t "$IMAGE" \
  .

printf '==> starting %s\n' "$CONTAINER"
docker run -d \
  --platform "$DOCKER_PLATFORM" \
  --add-host host.docker.internal:host-gateway \
  --name "$CONTAINER" \
  -p "127.0.0.1:${HOST_PORT}:18789" \
  -e "OPENCLAW_GATEWAY_TOKEN=${OPENCLAW_GATEWAY_TOKEN}" \
  "${docker_proxy_env[@]+"${docker_proxy_env[@]}"}" \
  "$IMAGE" >/dev/null

printf '==> waiting for OpenClaw readiness endpoint\n'
ready=0
for _ in $(seq 1 90); do
  if curl --noproxy '*' -fsS --max-time 2 "http://127.0.0.1:${HOST_PORT}/readyz" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
[[ "$ready" -eq 1 ]] || fail "OpenClaw readiness endpoint did not become ready"

printf '==> applying Agent Hub model through ai-agent-switch\n'
docker exec -e HOME=/root "$CONTAINER" ai-agent-switch provider init \
  --id aiproxy \
  --name "AI Proxy" \
  --base-url http://host.docker.internal:15721/v1 \
  --api-key-env AIPROXY_API_KEY \
  --model glm-4.6:chat_completions:llm \
  --default-model glm-4.6 \
  --json >/dev/null
docker exec -e HOME=/root "$CONTAINER" ai-agent-switch client configure \
  --client openclaw \
  --slot main=aiproxy/glm-4.6 \
  -y \
  --json | python3 -c 'import json, sys; payload=json.load(sys.stdin); assert payload["applied"] is True, payload'

docker exec -e HOME=/root "$CONTAINER" ai-agent-switch client show openclaw --json | python3 -c 'import json, sys; payload=json.load(sys.stdin); assert payload["providerId"] == "aiproxy", payload; assert payload["modelId"] == "glm-4.6", payload'
docker exec "$CONTAINER" sh -lc 'grep -q "\"primary\": \"aiproxy/glm-4.6\"" /root/.openclaw/openclaw.json'
docker exec "$CONTAINER" sh -lc 'grep -q "^OPENCLAW_GATEWAY_TOKEN=sk-openclaw-smoke-local-token$" /root/.openclaw/.env'
docker exec "$CONTAINER" node -e 'const fs=require("fs"); const cfg=JSON.parse(fs.readFileSync("/root/.openclaw/openclaw.json","utf8")); if (cfg.gateway?.auth?.token !== process.env.OPENCLAW_GATEWAY_TOKEN) throw new Error("gateway token is not configured"); if (!Array.isArray(cfg.gateway?.trustedProxies) || cfg.gateway.trustedProxies.length === 0) throw new Error("gateway.trustedProxies is not configured"); if ("dangerouslyDisableDeviceAuth" in (cfg.gateway?.controlUi || {})) throw new Error("retired dangerouslyDisableDeviceAuth must not be present");'
docker exec "$CONTAINER" openclaw dashboard --json | python3 -c 'import json, sys; payload=json.load(sys.stdin); assert payload.get("ok") is True and "bootstrapToken=" in payload.get("browserUrl", "") and "bootstrapProfile=owner" in payload.get("browserUrl", ""), payload'
curl --noproxy '*' -fsS --max-time 5 \
  -H "X-Forwarded-For: 203.0.113.42" \
  -H "X-Forwarded-Proto: https" \
  -H "X-Forwarded-Host: demo.sealosbja.site" \
  "http://127.0.0.1:${HOST_PORT}/" >/dev/null || fail "Control UI failed behind forwarded proxy headers"

printf '==> verifying Desktop Devbox start_script contract (/init + sleep infinity)\n'
MOCK_LOG="$(mktemp)"
python3 - "$MOCK_PORT" "$MOCK_LOG" <<'PY' &
import http.server, json, sys

port = int(sys.argv[1])
log_path = sys.argv[2]

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        with open(log_path, "a") as f:
            f.write(f"GET {self.path}\n")
        if self.path == "/v1/models":
            body = json.dumps({
                "object": "list",
                "data": [
                    {"id": "deepseek-v4-pro", "object": "model"},
                    {"id": "gpt-5.4", "object": "model"},
                ],
            }).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/fail/v1/models":
            self.send_response(502)
            self.end_headers()
            self.wfile.write(b"bad gateway")
        else:
            self.send_response(404)
            self.end_headers()
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode("utf-8", "replace")
        with open(log_path, "a") as f:
            f.write(f"POST {self.path} {raw}\n")
        if self.path == "/v1/chat/completions":
            try:
                req = json.loads(raw)
            except json.JSONDecodeError:
                req = {}
            if req.get("stream"):
                chunks = [
                    {
                        "id": "chatcmpl-smoke",
                        "object": "chat.completion.chunk",
                        "model": "deepseek-v4-pro",
                        "choices": [{
                            "index": 0,
                            "delta": {"role": "assistant", "content": "MOCK_OPENCLAW_CHAT_OK"},
                            "finish_reason": None,
                        }],
                    },
                    {
                        "id": "chatcmpl-smoke",
                        "object": "chat.completion.chunk",
                        "model": "deepseek-v4-pro",
                        "choices": [{
                            "index": 0,
                            "delta": {},
                            "finish_reason": "stop",
                        }],
                    },
                ]
                sse = "".join(f"data: {json.dumps(chunk)}\n\n" for chunk in chunks) + "data: [DONE]\n\n"
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                self.wfile.write(sse.encode())
            else:
                body = json.dumps({
                    "id": "chatcmpl-smoke",
                    "object": "chat.completion",
                    "model": "deepseek-v4-pro",
                    "choices": [{
                        "index": 0,
                        "message": {"role": "assistant", "content": "MOCK_OPENCLAW_CHAT_OK"},
                        "finish_reason": "stop",
                    }],
                }).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(body)
        else:
            self.send_response(404)
            self.end_headers()

http.server.ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
PY
MOCK_PID=$!
sleep 1

docker run -d \
  --platform "$DOCKER_PLATFORM" \
  --add-host host.docker.internal:host-gateway \
  --name "$DEVBOX_CONTAINER" \
  -p "127.0.0.1:${DEVBOX_HOST_PORT}:19789" \
  --entrypoint /init \
  "${docker_proxy_env[@]+"${docker_proxy_env[@]}"}" \
  "$IMAGE" \
  /bin/sh -c "sleep infinity" >/dev/null
sleep 2

# 1) Missing OPENCLAW_GATEWAY_TOKEN must fail fast
if docker exec "$DEVBOX_CONTAINER" /opt/agent/bin/start >/dev/null 2>&1; then
  fail "missing OPENCLAW_GATEWAY_TOKEN must exit non-zero"
fi

# 2) OPENAI_* configured + /models returning 502 must fail fast (Option A, zero fallback)
if docker exec \
  -e AGENT_PORT=19789 \
  -e OPENCLAW_GATEWAY_TOKEN="$OPENCLAW_GATEWAY_TOKEN" \
  -e OPENAI_API_KEY=sk-hermes-smoke-key \
  -e "OPENAI_BASE_URL=http://host.docker.internal:${MOCK_PORT}/fail/v1" \
  "$DEVBOX_CONTAINER" /opt/agent/bin/start >/dev/null 2>&1; then
  fail "/models 502 must fail fast without silent fallback"
fi

# 3) Valid AGENT_PORT=19789 + OPENAI_* -> configures sealos-ai-gateway & serves /readyz on custom port
docker exec -d \
  -e AGENT_PORT=19789 \
  -e OPENCLAW_GATEWAY_TOKEN="$OPENCLAW_GATEWAY_TOKEN" \
  -e OPENAI_API_KEY=sk-hermes-smoke-key \
  -e "OPENAI_BASE_URL=http://host.docker.internal:${MOCK_PORT}/v1" \
  "$DEVBOX_CONTAINER" /opt/agent/bin/start

devbox_ready=0
for _ in $(seq 1 45); do
  if curl --noproxy '*' -fsS --max-time 2 "http://127.0.0.1:${DEVBOX_HOST_PORT}/readyz" >/dev/null 2>&1; then
    devbox_ready=1
    break
  fi
  sleep 2
done
[[ "$devbox_ready" -eq 1 ]] || fail "OpenClaw Devbox start_script did not become ready on AGENT_PORT=19789"

docker exec "$DEVBOX_CONTAINER" node -e '
  const fs = require("fs");
  const cfg = JSON.parse(fs.readFileSync("/root/.openclaw/openclaw.json", "utf8"));
  if (cfg.gateway?.port !== 19789) throw new Error(`expected gateway.port 19789, got ${cfg.gateway?.port}`);
  if (cfg.agents?.defaults?.model?.primary !== "sealos-ai-gateway/deepseek-v4-pro") {
    throw new Error(`unexpected primary model: ${cfg.agents?.defaults?.model?.primary}`);
  }
  const gw = cfg.models?.providers?.["sealos-ai-gateway"];
  if (!gw || gw.api !== "openai-completions") throw new Error("missing sealos-ai-gateway openai-completions provider");
  if (gw.apiKey?.source !== "env" || gw.apiKey?.id !== "OPENAI_API_KEY") throw new Error("unexpected sealos-ai-gateway apiKey source");
'
docker exec -e OPENAI_API_KEY=sk-hermes-smoke-key "$DEVBOX_CONTAINER" \
  /opt/agent/bin/start config validate --json \
  | python3 -c 'import json, sys; payload=json.load(sys.stdin); assert payload["valid"] is True, payload'

docker exec "$DEVBOX_CONTAINER" \
  /opt/agent/bin/start dashboard --json \
  | python3 -c 'import json, sys; payload=json.load(sys.stdin); assert payload.get("ok") is True and payload.get("port") == 19789 and "bootstrapToken=" in payload.get("browserUrl", ""), payload'

docker exec -e OPENAI_API_KEY=sk-hermes-smoke-key "$DEVBOX_CONTAINER" \
  /opt/agent/bin/start agent --local --agent main --message "Say hi" --json \
  | python3 -c 'import json, sys; payload=json.load(sys.stdin); text=json.dumps(payload); assert "MOCK_OPENCLAW_CHAT_OK" in text, payload'
grep -q "POST /v1/chat/completions" "$MOCK_LOG" || fail "expected OpenClaw to route to /v1/chat/completions"

# 4) Explicit aiproxy choice via ai-agent-switch / openclaw.json is preserved across restarts even when OPENAI_* remains
docker exec "$DEVBOX_CONTAINER" pkill -KILL -f "openclaw" >/dev/null 2>&1 || true
sleep 1
docker exec -e HOME=/root "$DEVBOX_CONTAINER" ai-agent-switch provider init \
  --id aiproxy \
  --name "AI Proxy" \
  --base-url "http://host.docker.internal:${MOCK_PORT}/v1" \
  --api-key-env AIPROXY_API_KEY \
  --model glm-4.6:chat_completions:llm \
  --default-model glm-4.6 \
  --json >/dev/null
docker exec -e HOME=/root "$DEVBOX_CONTAINER" ai-agent-switch client configure \
  --client openclaw \
  --slot main=aiproxy/glm-4.6 \
  -y \
  --json >/dev/null
docker exec -d \
  -e AGENT_PORT=19789 \
  -e OPENCLAW_GATEWAY_TOKEN="$OPENCLAW_GATEWAY_TOKEN" \
  -e AIPROXY_API_KEY=sk-hermes-aiproxy-key \
  -e OPENAI_API_KEY=sk-hermes-smoke-key \
  -e "OPENAI_BASE_URL=http://host.docker.internal:${MOCK_PORT}/v1" \
  "$DEVBOX_CONTAINER" /opt/agent/bin/start
sleep 4
docker exec "$DEVBOX_CONTAINER" node -e '
  const fs = require("fs");
  const cfg = JSON.parse(fs.readFileSync("/root/.openclaw/openclaw.json", "utf8"));
  if (cfg.agents?.defaults?.model?.primary !== "aiproxy/glm-4.6") {
    throw new Error(`expected preserved primary aiproxy/glm-4.6, got ${cfg.agents?.defaults?.model?.primary}`);
  }
'

printf '==> OpenClaw smoke passed\n'

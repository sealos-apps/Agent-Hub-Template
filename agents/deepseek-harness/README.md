# DeepSeek Harness

Preinstalled DeepSeek Harness (`@deepseek-ai/dsh`) web workbench adapter built on Node 24 and `ghcr.io/sealos-apps/agent-devbox-base`.

## Runtime behavior

- Runs `/opt/agent/bin/start` on port `3080` (`AGENT_PORT`).
- Dynamically binds the container's concrete non-loopback IPv4 address (required by `dsh web`, which rejects `0.0.0.0`).
- When `SANDBOX_PUBLIC_HOST` is set, passes `--public-url "https://${SANDBOX_PUBLIC_HOST}" --trusted-host "${SANDBOX_PUBLIC_HOST}"`.
- When `OPENAI_API_KEY` and `OPENAI_BASE_URL` (or `AGENT_MODEL_APIKEY` / `AGENT_MODEL_BASEURL`) are set, discovers available models from `${OPENAI_BASE_URL}/models` and writes/refreshes a `sealos-ai-gateway` provider in `${DSH_HOME}/profiles/web/cordis.patch.yml` referencing `apiKeyEnv: OPENAI_API_KEY` (no secret written to disk). Fails fast if `/models` is unreachable or returns no models, while leaving `${DSH_HOME}/profiles/web/cordis.patch.yml` untouched when another provider (such as `aiproxy`) is explicitly configured.
- Opening the web UI before connecting preserves preferences such as `welcomeNoticeVersion`. If either gateway credential is missing at startup, the script removes `sealos-ai-gateway` and clears the default model only if it still uses that provider.

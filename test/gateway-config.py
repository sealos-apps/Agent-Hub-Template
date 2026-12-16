import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

from ruamel.yaml import YAML


class Gateway(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/v1/models" or self.headers.get("Authorization") != "Bearer test-key":
            self.send_error(403)
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"data":[{"id":"deepseek-chat"},{"id":"deepseek-v4-pro"}]}')


def check(agent, root, url):
    home = root / agent
    binaries = home / "bin"
    binaries.mkdir(parents=True)
    for command in ("dsh", "openclaw", "hermes"):
        (binaries / command).symlink_to(shutil.which("true"))
    (binaries / "python").symlink_to(sys.executable)
    (home / "node_modules").symlink_to(Path("test/gateway-local/node_modules").resolve())
    env = dict(
        PATH=f"{binaries}:{os.environ['PATH']}", AGENT_HOME=str(home), PYTHONPATH=os.pathsep.join(sys.path),
        AGENT_WORKSPACE=str(home), HERMES_HOME=str(home), HERMES_VENV=str(home),
        HERMES_DEFAULTS_DIR=str(home / "defaults"), API_SERVER_KEY="test-api-server-key",
        OPENCLAW_STATE_DIR=str(home), OPENCLAW_DEFAULTS_DIR=str(home / "defaults"),
        OPENCLAW_WORKSPACE=str(home), OPENCLAW_GATEWAY_TOKEN="test-token",
        DSH_HOME=str(home), DSH_WEB_HOST="127.0.0.1",
    )
    installer = Path(f"agents/{agent}/install.sh").read_text().split('\nmain "$@"')[0]
    installer = installer.replace('export PATH="', 'export PATH="${AGENT_HOME}/bin:')
    subprocess.run(["bash", "-c", installer + """
if declare -F write_default_config >/dev/null; then write_default_config; fi
write_start_script
bash -n "$AGENT_HOME/bin/start"
"""], env=env, check=True, timeout=15)
    config = home / {
        "deepseek-harness": "profiles/web/cordis.patch.yml",
        "openclaw": "openclaw.json",
        "hermes-agent": "config.yaml",
    }[agent]
    yaml = YAML()
    gateway = "sealos-ai-gateway"

    def start(**credentials):
        subprocess.run([binaries / "start"], env={**env, **credentials}, check=True, umask=0o022, timeout=15)
        return yaml.load(config)

    def connect():
        return start(OPENAI_API_KEY="test-key", OPENAI_BASE_URL=url)

    def save(data):
        if agent == "openclaw":
            config.write_text(json.dumps(data))
        else:
            yaml.dump(data, config)

    secret = "leakme"

    def assert_invalid(path, malformed, diagnostic):
        path.write_text(malformed)
        result = subprocess.run([binaries / "start"], env=env, capture_output=True, text=True, timeout=15)
        assert result.returncode != 0
        assert secret not in result.stdout + result.stderr
        assert f"{path}{diagnostic}" in result.stderr
        assert path.read_text() == malformed

    if agent == "deepseek-harness":
        config.parent.mkdir(parents=True)
        assert_invalid(config, f"- config: {{Authorization: Bearer {secret}}} ]\n", ":1:")
        config.write_text("")
        assert connect()[1]["config"]["provider"] == gateway
        assert start() == []
        ui = {"id": "ui-settings-general", "config": {"welcomeNoticeVersion": "1.0"}}
        save([ui])
        initial = connect()
        assert ui in initial
        plugins = {item["id"]: item["config"] for item in initial}
        provider = plugins["llm-pi-ai"]["providers"][gateway]
        assert provider["apiKeyEnv"] == "OPENAI_API_KEY"
        assert provider["models"] == [{"id": "deepseek-chat"}, {"id": "deepseek-v4-pro"}]
        provider["baseURL"] = "https://old.invalid"
        plugins["agent-default-model"]["model"] = "deepseek-chat"
        plugins["llm-pi-ai"]["providers"]["other"] = {"displayName": "Other"}
        save(initial)
        before = config.read_bytes()
        try:
            start(OPENAI_API_KEY="invalid", OPENAI_BASE_URL=url)
        except subprocess.CalledProcessError:
            assert config.read_bytes() == before
        else:
            raise AssertionError("Expected model discovery to fail")

        disabled = [{"id": plugin, "disabled": True} for plugin in ("llm-pi-ai", "agent-default-model")]
        save(disabled + initial)

    data = connect()
    assert "deepseek-v4-pro" in config.read_text()
    assert "test-key" not in config.read_text()
    if agent == "deepseek-harness":
        provider["baseURL"] = url
        assert data == disabled + initial
        enabled = [{"id": plugin, "disabled": False} for plugin in ("llm-pi-ai", "agent-default-model")]
        provider["baseURL"] = "https://old.invalid"
        save(initial + enabled)
        provider["baseURL"] = url
        assert connect() == initial + enabled
        older = [
            {"id": "llm-pi-ai", "config": {"providers": {gateway: {"baseURL": "https://old.invalid"}}}},
            {"id": "agent-default-model", "config": {"provider": gateway, "model": "old", "reasoningEffort": "high"}},
            {"id": "agent-default-model", "disabled": False, "config": {"provider": gateway, "model": "old"}},
        ]
        save(older + data)
    elif agent == "openclaw":
        malformed = f'{{"apiKey":{secret}}}'
        assert_invalid(config, malformed, " (SyntaxError)")
        save(data)
        catalogs = [home / "agents" / name / "agent" / "models.json" for name in ("main", "second")]
        other = {"aiproxy": {"models": [{"id": "custom"}]}}
        for catalog in catalogs:
            catalog.parent.mkdir(parents=True)
        assert_invalid(catalogs[0], malformed, " (SyntaxError)")
        for catalog in catalogs:
            catalog.write_text(json.dumps({"providers": {**data["models"]["providers"], **other}, "version": 1}))
    elif agent == "hermes-agent":
        assert_invalid(config, f"api_key: {secret}: invalid\n", ":1:")
        save(data)
        config.chmod(0o600)
    disconnected = start()
    assert gateway not in config.read_text()
    assert "deepseek-v4-pro" not in config.read_text()
    if agent == "deepseek-harness":
        remaining = {"id": "llm-pi-ai", "config": {"providers": {"other": {"displayName": "Other"}}}}
        assert disconnected == [{"id": "agent-default-model", "disabled": False}] + disabled + [ui, remaining]
        plugins = {item["id"]: item["config"] for item in data if "config" in item}
        providers = plugins["llm-pi-ai"]["providers"]
        plugins["agent-default-model"].update(provider="aiproxy", model="custom")
    elif agent == "openclaw":
        for catalog in catalogs:
            assert json.loads(catalog.read_text()) == {"providers": other, "version": 1}
        providers = data["models"]["providers"]
        data["agents"]["defaults"]["model"]["primary"] = "aiproxy/custom"
    else:
        assert config.stat().st_mode & 0o777 == 0o600
        providers = data["providers"]
        data["model"].update(provider="aiproxy", default="custom")
    providers["aiproxy"] = {"name": "Keep me"}
    save(data)
    assert connect() == data
    if agent == "deepseek-harness":
        data.extend(enabled)
        save(data)
        assert connect() == data
    del providers[gateway]
    assert start(OPENAI_API_KEY="test-key") == data
    assert start() == data


with HTTPServer(("127.0.0.1", 0), Gateway) as server, tempfile.TemporaryDirectory() as tmp:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    for agent in sys.argv[1:] or ("deepseek-harness", "openclaw", "hermes-agent"):
        check(agent, Path(tmp), f"http://127.0.0.1:{server.server_port}/v1")
        print(f"{agent} gateway configuration passed")

#!/usr/bin/env bash
set -eu
export RXCODE_TEST_MODEL=1
export CODEX_HOME="$HOME/test-codex"
mkdir -p "$CODEX_HOME"
cat > "$CODEX_HOME/config.toml" <<EOF
model = "gpt-5"
model_provider = "fixture"
[model_providers.fixture]
name = "Local test fixture"
base_url = "http://127.0.0.1:18889/v1"
wire_api = "responses"
EOF
export ANTHROPIC_BASE_URL=http://127.0.0.1:18889 ANTHROPIC_AUTH_TOKEN=fixture
export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
python3 "$(dirname "$0")/opencode.py" &
pid=$!
trap 'kill "$pid" || true' EXIT
swift test -j 1 --filter installedProvider

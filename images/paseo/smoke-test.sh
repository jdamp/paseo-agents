#!/usr/bin/env bash
set -euo pipefail

image="${1:?usage: smoke-test.sh IMAGE}"
container="paseo-smoke-${RANDOM}-$$"
adapter_version="$(docker image inspect --format '{{index .Config.Labels "io.paseo.pi-mcp-adapter.version"}}' "$image")"
cleanup() { docker rm --force "$container" >/dev/null 2>&1 || true; }
trap cleanup EXIT

docker run --rm --env "EXPECTED_ADAPTER_VERSION=${adapter_version}" "$image" sh -euc '
  test "$(id -u)" != 0
  test "$(id -un)" = paseo
  test -z "${OPENAI_API_KEY:-}${GITHUB_TOKEN:-}${GH_TOKEN:-}${TELEGRAM_BOT_TOKEN:-}${SUPERVISOR_TOKEN:-}"
  test ! -e "$HOME/.config/pi/mcp.json"
  test ! -e "$HOME/.codex/auth.json"
  paseo --version
  codex --version
  pi --version
  command -v pi-mcp-adapter
  test "$(node -p "require(\"/opt/paseo-agent-tools/node_modules/pi-mcp-adapter/package.json\").version")" = "$EXPECTED_ADAPTER_VERSION"
  git --version
  go version
  cc --version | head -1
  psql --version
  pg_isready --version
  playwright --version
  gh --version
  kubectl version --client
  kustomize version
  helm version --short
  sops --version
  kubeseal --version
  fd --version
  rg --version | head -1
  touch /workspace/non-root-write-test
  rm /workspace/non-root-write-test
'

# Exercise compilation and the actual browser as the runtime user, including
# when a persistent home hides files from the image's original home directory.
docker run --rm -i --tmpfs /home/paseo:uid=1000,gid=1000 "$image" sh -euc '
  tmp="$(mktemp -d)"
  trap '\''rm -rf "$tmp"'\'' EXIT
  printf '\''package main\nimport "fmt"\nfunc main() { fmt.Print("go-smoke-ok") }\n'\'' > "$tmp/main.go"
  test "$(GOTOOLCHAIN=local go run "$tmp/main.go")" = go-smoke-ok
  node
' <<'JS'
const { chromium } = require('/opt/paseo-agent-tools/node_modules/playwright');
const { existsSync } = require('node:fs');
const { createRequire } = require('node:module');
const paseoServer = '/usr/local/lib/node_modules/@getpaseo/server';
(async () => {
  if (existsSync(`${paseoServer}/node_modules/@esbuild/linux-x64/bin/esbuild`)) {
    const esbuild = createRequire(`${paseoServer}/package.json`)('esbuild');
    const { code } = await esbuild.transform('const answer: number = 42;', { loader: 'ts' });
    if (code.trim() !== 'const answer = 42;') throw new Error('Unexpected esbuild output');
  }
  const browser = await chromium.launch();
  try {
    const page = await browser.newPage();
    await page.setContent('<title>playwright-smoke-ok</title>');
    if (await page.title() !== 'playwright-smoke-ok') throw new Error('Unexpected page title');
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
JS

docker run --detach --name "$container" --tmpfs /home/paseo:uid=1000,gid=1000 --tmpfs /workspace:uid=1000,gid=1000 "$image" >/dev/null
for _ in $(seq 1 60); do
  status="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container")"
  case "$status" in
    healthy) break ;;
    unhealthy) docker logs "$container"; exit 1 ;;
  esac
  sleep 1
done
test "$(docker inspect --format '{{.State.Health.Status}}' "$container")" = healthy
docker exec --user paseo "$container" node -e 'require("http").get("http://127.0.0.1:6767/", response => process.exit(response.statusCode < 400 ? 0 : 1)).on("error", () => process.exit(1))'
provider_json="$(docker exec --user paseo "$container" paseo provider ls --json)"
printf '%s\n' "$provider_json"
printf '%s\n' "$provider_json" | jq -e 'tostring | test("codex"; "i") and test("pi"; "i")' >/dev/null
docker exec --user paseo "$container" sh -euc 'test "$(id -u)" != 0; touch /workspace/daemon-write-test'
docker exec --user paseo "$container" paseo workspace create --isolation local --path /workspace --title ci-smoke-test --json

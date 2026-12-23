#!/bin/zsh
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CODEX="$(command -v codex 2>/dev/null || true)"
if [[ -z "$CODEX" || ! -x "$CODEX" ]]; then
  for candidate in "$HOME"/.nvm/versions/node/*/bin/codex(N); do
    if [[ -x "$candidate" ]]; then CODEX="$candidate"; fi
  done
fi
if [[ -z "$CODEX" || ! -x "$CODEX" ]]; then
  echo "找不到 Codex CLI。"
  read -r "?按回车关闭…"
  exit 1
fi

# codex 使用 #!/usr/bin/env node；从 Finder/Terminal 启动时 PATH 可能不含 NVM。
export PATH="${CODEX:h}:$PATH"
cd "$ROOT" || {
  echo "找不到项目目录：$ROOT"
  read -r "?按回车关闭…"
  exit 1
}
unset NO_COLOR
export COLORTERM=truecolor
exec "$CODEX" "$@"

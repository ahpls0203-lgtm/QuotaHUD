#!/bin/bash
# 封装独立自包含的 QuotaHUD.app（含应用图标及双平台采集服务）
set -euo pipefail
cd "$(dirname "$0")"
SHELL_DIR="$PWD"
ROOT="$(cd .. && pwd -P)"
APP="$SHELL_DIR/dist/QuotaHUD.app"
B="$SHELL_DIR/.build"
RES_DIR="$SHELL_DIR/resources"
mkdir -p "$B" "$SHELL_DIR/dist" "$RES_DIR"
export CLANG_MODULE_CACHE_PATH="$B/mc"

echo "[1/3] 编译 QuotaHUD.swift"
swiftc -O -target "$(uname -m)-apple-macos12.0" -o "$B/QuotaHUD" QuotaHUD.swift GeminiPanel.swift PanelSession.swift

echo "[2/3] 封装独立 QuotaHUD.app（含图标与内置服务/前端）"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/hub"
cp "$B/QuotaHUD" "$APP/Contents/MacOS/QuotaHUD"
cp "$RES_DIR/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/hub/providers.py" "$ROOT/hub/server.py" "$ROOT/hub/activity.py" "$APP/Contents/Resources/hub/"
cp Info.plist.template "$APP/Contents/Info.plist"
chmod -R u+rwX,go+rX "$APP"
echo "[3/3] 本地 ad-hoc 签名"
codesign --force --deep -s - "$APP"
echo "OK: $APP"

if [ "${1:-}" = "--selftest" ]; then
  echo "[selftest] 校验签名与 Python 模块语法（只读不生成 __pycache__）"
  codesign --verify --deep --strict "$APP"
  python3 -B -c 'import ast, pathlib, sys; [ast.parse(p.read_text(encoding="utf-8"), filename=str(p)) for p in pathlib.Path(sys.argv[1]).glob("*.py")]' "$APP/Contents/Resources/hub"
  test -f "$APP/Contents/Resources/hub/activity.py"
  test ! -d "$APP/Contents/Resources/hub/__pycache__"
  echo "[selftest] 全部通过"
fi

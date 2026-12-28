#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 -B tests/usage_test.py -v
# 测试进程有独立偏好域，内容由本机夹具提供。
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quotahud-tests.XXXXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
sed '/^@main/,$d' shell/QuotaHUD.swift > "$test_dir/main.swift"
cat tests/panel.swift >> "$test_dir/main.swift"
swiftc -target "$(uname -m)-apple-macos12.0" "$test_dir/main.swift" shell/GeminiPanel.swift shell/PanelSession.swift -o "$test_dir/QuotaPanelTests"
"$test_dir/QuotaPanelTests"

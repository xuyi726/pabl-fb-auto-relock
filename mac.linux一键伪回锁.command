#!/usr/bin/env bash
# macOS 访达双击启动器（自动打开终端并执行同目录 mac.linux一键伪回锁.sh）
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
exec bash "$SCRIPT_DIR/mac.linux一键伪回锁.sh" "$@"

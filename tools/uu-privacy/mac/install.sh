#!/bin/sh
# 安装 macOS 版 UU 隐私屏助手（LaunchAgent，登录时启动）。
# 首次运行后要在 系统设置 → 隐私与安全性 → 辅助功能 里允许 uu-privacy。
set -e
here=$(cd "$(dirname "$0")" && pwd)
dir="$HOME/Library/Application Support/UUPrivacy"
bin="$dir/uu-privacy"
agent="$HOME/Library/LaunchAgents/com.uu.privacy.plist"
mkdir -p "$dir" "$HOME/Library/LaunchAgents"
swiftc -O "$here/main.swift" -o "$dir/uu-privacy.new" -framework OpenDirectory
codesign --force --sign - --identifier com.uu.privacy "$dir/uu-privacy.new"
launchctl bootout "gui/$(id -u)/com.uu.privacy" 2>/dev/null || true
mv -f "$dir/uu-privacy.new" "$bin"
sed "s|__BIN__|$bin|" "$here/com.uu.privacy.plist" > "$agent"
launchctl bootstrap "gui/$(id -u)" "$agent"
sleep 2
tail -2 "$dir/log.txt"

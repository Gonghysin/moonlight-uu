#!/bin/sh
# 安装 Linux 版 UU 隐私屏助手（systemd 用户服务，不需要 root）
set -e
dir="$HOME/.local/share/uu-privacy"
mkdir -p "$dir" "$HOME/.config/systemd/user"
here=$(cd "$(dirname "$0")" && pwd)
install -m 755 "$here/uu-privacy.py" "$dir/uu-privacy.py"
install -m 644 "$here/uu-privacy.service" "$HOME/.config/systemd/user/uu-privacy.service"
systemctl --user daemon-reload
systemctl --user enable uu-privacy.service
systemctl --user restart uu-privacy.service
sleep 1
systemctl --user --no-pager status uu-privacy.service | head -5

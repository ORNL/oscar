#!/usr/bin/env bash
# Double-click launcher for OSCAR Guided Installer (macOS & Linux)
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -P -- "$script_parent" && pwd -P)

if command -v python3 >/dev/null 2>&1 && python3 -c 'import sys; assert sys.version_info >= (3, 8)' >/dev/null 2>&1; then
    exec python3 "$script_dir/oscar-installer-server.py" "$@"
fi

echo "NOTICE: Python 3.8+ was not detected; launching terminal OSCAR USB Creator wizard instead..."
exec bash "$script_dir/create-autoinstall-usb.sh" --tui "$@"

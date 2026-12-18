#!/usr/bin/env bash
# Double-click macOS Finder launcher for OSCAR Guided Installer
# Note: If macOS Gatekeeper warns on first open from Downloads, open
# System Settings -> Privacy & Security -> Open Anyway (or run `bash Install-OSCAR.sh` in Terminal).
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -P -- "$script_parent" && pwd -P)

exec bash "$script_dir/Install-OSCAR.sh" "$@"

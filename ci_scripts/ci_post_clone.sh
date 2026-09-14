#!/bin/sh
set -eu

# Xcode Cloud starts in ci_scripts; generate the project at the repository root.
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "${CI_PRIMARY_REPOSITORY_PATH:-$SCRIPT_DIR/..}"

if ! command -v xcodegen >/dev/null 2>&1; then
    export HOMEBREW_NO_AUTO_UPDATE=1
    export HOMEBREW_NO_INSTALL_CLEANUP=1
    brew install xcodegen
fi

xcodegen generate --spec project.yml

#!/bin/bash
set -euo pipefail

# Builds and signs Release dist/PurePad.app (including embedded PurePadFinderSync.appex)
# using auto-detected "PurePad Dev" certificate (or SIGN_IDENTITY env override / ad-hoc "-" fallback).
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
exec "$ROOT_DIR/build_dmg.sh" --app-only "$@"

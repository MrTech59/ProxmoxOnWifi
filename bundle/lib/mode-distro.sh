#!/usr/bin/env bash
# Normal Linux distro build workflow placeholder (Phase 1 front-door only).
#
# The normal-distro builder lands in a later phase. Keep this stub side-effect
# free: no downloads, cache writes, package changes, or target mutation.
set -Eeuo pipefail

die() { printf 'build-locally: error: %s\n' "$*" >&2; exit 1; }

die "normal Linux distro workflow is not implemented yet (Phase 1 adds only the workflow selector/front door); use --target proxmox for the existing Proxmox VE workflow"

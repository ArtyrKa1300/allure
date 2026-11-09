#!/usr/bin/env bash
# Reuse a published commit image on dispatch/reruns instead of replacing its tag.
# Inputs: IMAGE_REF, GITHUB_OUTPUT. Docker uses the preceding GHCR login.
set -euo pipefail

: "${IMAGE_REF:?IMAGE_REF is required}"
: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"

error_file=$(mktemp)
trap 'rm -f "$error_file"' EXIT

if docker buildx imagetools inspect "$IMAGE_REF" >/dev/null 2>"$error_file"; then
  printf 'exists=true\n' >> "$GITHUB_OUTPUT"
elif [ "$(cat "$error_file")" = "ERROR: ${IMAGE_REF}: not found" ]; then
  printf 'exists=false\n' >> "$GITHUB_OUTPUT"
else
  echo "Cannot establish whether the image exists; refusing to rebuild its SHA tag." >&2
  exit 1
fi

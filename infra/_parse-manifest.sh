#!/usr/bin/env bash
# _parse-manifest.sh — parse runtime-secrets.txt manifest, output valid names line by line.
# Usage: _parse-manifest.sh <path-to-manifest>
# Exit codes: 0 ok, 1 invalid entry detected, 2 file not found.
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: _parse-manifest.sh <manifest-path>" >&2
  exit 2
fi

manifest_path="$1"
if [ ! -f "$manifest_path" ]; then
  echo "manifest not found: $manifest_path" >&2
  exit 2
fi

valid_re='^[A-Z][A-Z0-9_]{0,63}$'

while IFS= read -r line || [ -n "$line" ]; do
  # strip CR (in case of Windows line endings)
  line="${line%$'\r'}"
  # skip empty and comment lines
  case "$line" in
    ''|'#'*) continue ;;
  esac
  if [[ ! "$line" =~ $valid_re ]]; then
    echo "invalid manifest entry: '$line'" >&2
    exit 1
  fi
  echo "$line"
done < "$manifest_path"

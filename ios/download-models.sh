#!/usr/bin/env bash
# Fetch only missing assets. Verify against the same hashes used by the iOS build.
set -euo pipefail
cd "$(dirname "$0")/.."
manifest=shared/tests/MODEL_SHA256.txt
sensevoice=https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main
vad=https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx
tmp=$(mktemp -d "${TMPDIR:-/tmp}/shengji-models.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

fetch() {
    local target="ios/Resources/models/$1" url="$2" hash part
    hash=$(awk -v path="$target" '$2 == path {print $1}' "$manifest")
    [[ ${#hash} == 64 ]] || { echo "Missing SHA-256 for $target" >&2; return 1; }
    if [[ -f "$target" ]]; then
        if printf '%s  %s\n' "$hash" "$target" | shasum -a 256 -c - >/dev/null; then
            return 0
        fi
        echo "Unexpected file at $target. Back it up and move it aside before retrying." >&2
        return 1
    fi
    mkdir -p "$(dirname "$target")"
    part="$tmp/$(basename "$target")"
    curl --fail --location --retry 3 --proto '=https' --proto-redir '=https' -o "$part" "$url"
    printf '%s  %s\n' "$hash" "$part" | shasum -a 256 -c - >/dev/null
    mv "$part" "$target"
}

fetch sensevoice/model.int8.onnx "$sensevoice/model.int8.onnx"
fetch sensevoice/tokens.txt "$sensevoice/tokens.txt"
fetch vad/silero_vad.onnx "$vad"
shasum -a 256 -c "$manifest"

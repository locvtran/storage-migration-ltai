#!/bin/bash
# Ollama cold blob migration: nvme0n1 -> RAID0 (/mnt/storage)
# Follows the proven Tier1 storage-migration pattern: move-and-symlink
set -euo pipefail

SRC_BASE="/home/xadmin/models/ollama/blobs"
DST_BASE="/mnt/storage/models/ollama/blobs"
LOG_DIR="/home/xadmin/services/storage-migration/log"
MANIFEST="${LOG_DIR}/ollama-cold-$(date -u +%Y%m%dT%H%M%SZ).jsonl"

# Cold models: SHA -> display name (not referenced by any active service)
declare -A COLD_BLOBS=(
  ["sha256-fa8bc1182b7fd01c9bb070a1e119ff29e4806d153e7a7f7c02f2725bc83c6d3c"]="qwen3:32b"
  ["sha256-6e416d39200aae1cec3ea197c5a5ebbaf214ccddc9561bcc0ec7157c83b2a99b"]="qwen2.5:32b"
  ["sha256-3291abe70f16ee9682de7bfae08db5373ea9d6497e614aaad63340ad421d6312"]="mistral-small3.1:24b"
  ["sha256-b3a2c9a8fef9be8d2ef951aecca36a36b9ea0b70abe9359eab4315bf4cd9be01"]="devstral:24b"
  ["sha256-8f8c0c39d9e55f27d4e0bd04838de074fd405ef6190cb720614d2773d928b1b8"]="hf.co/Jackrong/Qwen3.5-27B-v2-GGUF:Q6_K"
  ["sha256-1fa8532d986d729117d6b5ac2c884824d0717c9468094554fd1d36412c740cfc"]="atlas-reasoner:q4km"
  ["sha256-9fddd9b57b678ca9f9f7b07b02c6f7107bc0f8b307e2383a68cf7a513e6ae0f5"]="gemma4-heretic:31b"
  ["sha256-9ea43be17d50a027501aa6adb51086291f1911eebca7e3761974440349b4c168"]="mistral-small-heretic:24b"
  ["sha256-5a5823bf87907d10c6af847a9562d7bde2a1838e8d8cfbb6cb1448fc2dbd8e91"]="qwen3.6-uncensored:27b"
  ["sha256-c5c7470cdef27febdaef9fa93bdd0be7d02ccbf4d7c7b2b6abfda9a397102c19"]="nemotron-nano-uncensored:9b"
)

mkdir -p "${DST_BASE}"
mkdir -p "${LOG_DIR}"

DRY_RUN="${1:-}"

echo "=== PREFLIGHT ===" 
total_size=0
for sha in "${!COLD_BLOBS[@]}"; do
  src="${SRC_BASE}/${sha}"
  if [[ -L "${src}" ]]; then
    echo "SKIP (already symlink): ${COLD_BLOBS[$sha]} -> $(readlink ${src})"
    unset COLD_BLOBS[$sha]
    continue
  fi
  if [[ ! -f "${src}" ]]; then
    echo "SKIP (not found): ${COLD_BLOBS[$sha]} (${sha})"
    unset COLD_BLOBS[$sha]
    continue
  fi
  size=$(stat -c%s "${src}")
  total_size=$((total_size + size))
  echo "PLANNED: ${COLD_BLOBS[$sha]} (${sha:0:16}..., $(numfmt --to=iec $size))"
done
echo "Total to move: $(numfmt --to=iec $total_size)"
echo ""

if [[ -n "${DRY_RUN}" ]]; then
  echo "DRY RUN - exiting. Run again without args to execute."
  exit 0
fi

echo "=== EXECUTING MIGRATION ==="
for sha in "${!COLD_BLOBS[@]}"; do
  src="${SRC_BASE}/${sha}"
  dst="${DST_BASE}/${sha}"
  label="${COLD_BLOBS[$sha]}"
  
  echo "MIGRATING: ${label}"
  
  # Phase 1: copy with integrity check
  echo "  Copying..."
  if ! cp "${src}" "${dst}"; then
    echo "  FAILED to copy ${src} -> ${dst}"
    rm -f "${dst}"
    echo "{\"op\":\"copy\",\"label\":\"${label}\",\"sha\":\"${sha}\",\"status\":\"failed\"}" >> "${MANIFEST}"
    continue
  fi
  
  # Phase 2: SHA256 verify
  echo "  Verifying SHA256..."
  src_sha=$(sha256sum "${src}" | cut -d' ' -f1)
  dst_sha=$(sha256sum "${dst}" | cut -d' ' -f1)
  if [[ "${src_sha}" != "${dst_sha}" ]]; then
    echo "  FAILED SHA mismatch! Source: ${src_sha:0:16}..., Dest: ${dst_sha:0:16}..."
    rm -f "${dst}"
    echo "{\"op\":\"verify\",\"label\":\"${label}\",\"sha\":\"${sha}\",\"status\":\"failed\"}" >> "${MANIFEST}"
    exit 1
  fi
  echo "  SHA256 OK: ${src_sha:0:32}..."
  
  # Phase 3: atomic symlink swap
  echo "  Swapping to symlink..."
  mv "${src}" "${src}.tomb"
  ln -s "${dst}" "${src}"
  mv "${src}.tomb" "${src}.tomb.bak" 2>/dev/null || true
  
  # Phase 4: verify symlink resolves
  if [[ -L "${src}" ]] && [[ -f "${src}" ]]; then
    echo "  OK: symlink resolves correctly"
  else
    echo "  CRITICAL: symlink check failed after swap!"
    echo "  Restoring..."
    rm -f "${src}"
    mv "${src}.tomb" "${src}"
    rm -f "${dst}"
    echo "{\"op\":\"restore\",\"label\":\"${label}\",\"sha\":\"${sha}\",\"status\":\"restored\"}" >> "${MANIFEST}"
    exit 1
  fi
  
  echo "{\"op\":\"migrate\",\"label\":\"${label}\",\"sha\":\"${sha}\",\"size\":\"$(stat -c%s "${dst}")\",\"dst\":\"${dst}\",\"status\":\"completed\"}" >> "${MANIFEST}"
  echo "  DONE"
  echo ""
done

echo ""
echo "=== COMPLETE ==="
echo "Manifest: ${MANIFEST}"
echo "nvme0n1 freed: $(numfmt --to=iec $total_size)"
echo ""
echo "Active Ollama models still on nvme0n1:"
ls -lh "${SRC_BASE}"/sha256-{8f8c0c39d9e5,043a363c6ca35,637dea2da635,4c7fee11ee9e,51ce67b6936e,8ad25d75a88d,7dde03037091,0ad33f4e726b,a99b7f834d75}* 2>/dev/null | awk '{print $9,$5}' || true

---
title: LT-AI NVMe → RAID 0 storage migration (Tier 1)
type: project
slug: storage-migration-ltai
status: planned
created: 2026-05-04
host: lt-ai
audience: any video-gen / infra agent picking this up
---

# LT-AI storage migration — Tier 1 handoff

**Author:** claude-code-ltai (session 2026-05-02 → 2026-05-04, three deep audits)
**Bottom line:** A safe, fully-audited plan to free ~46 GB on the LT-AI NVMe (`/mnt/ai-storage`, 92% full) by moving 4 verified-cold model artifacts to the RAID 0 (`/mnt/storage`, 22% full) using move-and-symlink. Script written, dry-run validated, NOT yet executed. This doc is the complete handoff so a video-gen agent can review the plan without re-doing the audit.

---

## Quick orientation

- **Disk pressure:** `/mnt/ai-storage` is 92% full (73 GB free). Up from 85% over 24 hours. Ongoing video-gen work keeps adding HOT models.
- **Plan:** Phase 1 = move + symlink (zero-disruption, reversible). Phase 2 = lazy cleanup of old path references (none required for Tier 1; documented for future Tier 2).
- **Script:** `/home/xadmin/services/storage-migration/migrate-tier1.sh` — 558 lines, hardened, dry-run validated.
- **Risk posture:** Conservative. Every Tier-1 item was cross-referenced against running processes, ComfyUI mmap state, custom-node configs, Lucy recipes, wan2gp handlers, OpenClaw configs, vault project-logs (last 36h), and Ollama tenancy. All 4 items verified-cold.

## Verification: targeted re-audit on 2026-05-04

| Item | Path | Size | Cold-verified by |
|---|---|---|---|
| HauhauCS Aggressive | `/mnt/ai-storage/models/llm/HauhauCS/` | 21 GB | (a) not in either Ollama tenant; (b) memory `feedback_hauhau_aggressive_failure_mode.md` says broken on tool schemas; (c) zero refs in services/scripts/openclaw/configs |
| Hunyuan video distilled | `/mnt/ai-storage/models/comfyui/diffusion_models/hunyuan_video_720_cfgdistill_fp8_e4m3fn.safetensors` | 13 GB | (a) only refs in `videogen-scripts/overnight-upgrade.sh:193,739` (download-time) and `archive/phase3_models.sh`; (b) wan2gp.service `disabled; inactive (dead)`; (c) ROUTING.md uses Wan 2.2 dual-MoE |
| LatentSync model staging | `/mnt/ai-storage/models/lipsync/latentsync/` | 7.5 GB | (a) custom-node `ComfyUI-LatentSyncWrapper/checkpoints/` is empty (placeholder file only); (b) staged area is not symlinked into ComfyUI's resolver path; (c) no script invokes it; (d) lipsync stack uses InfiniteTalk |
| SEEDVR2 3B fp16 | `/mnt/ai-storage/models/comfyui/SEEDVR2/seedvr2_ema_3b_fp16.safetensors` | 6.4 GB | (a) all 4 active refs (`generate_video.py:917`, `videogen_preflight.py:42`, `validate_visual_pipeline.sh:25`, `generate_showcase.py:280`) use the **7B fp8** variant; (b) 3B is a low-VRAM alternative, irrelevant on 32 GB 5090 |

Veto-delete (already gone, no-op): `unet/wan2.2_i2v_14b_480p_fp8_scaled.safetensors` — Loc explicit veto in `feedback_lucy_no_fp8_scaled_480p.md`. ROUTING.md flags as wrong-generation Wan 2.1.

## What's NOT in scope (and why)

These items would also free space, but I am **explicitly not moving them** without explicit go from Loc:

| Item | Size | Why holding |
|---|---|---|
| `models/wan22-training/` | 65 GB | Was actively read by Lucy v5 LoRA training process at audit time. Training now done, but high-noise pass + future retrains need it on fast NVMe. Hardcoded in `services/wan-lucy-train-launcher.sh:26,82`. |
| `checkpoints/ltx-2.3-22b-distilled-fp8.safetensors` | 28 GB | Lucy recipe `lucy-ltx23-i2v-v1.json` declares it as a required weight. Status "experimental" but staged for use. |
| `loras/ltx-2.3-22b-distilled-lora-384.safetensors` | 7.1 GB | `wan2gp/Wan2GP/models/ltx2/ltx2_handler.py:35` hardcodes the filename. wan2gp service dead but config is live tooling. |
| `checkpoints/ltx-2.3-22b-dev-nvfp4.safetensors` | 21 GB | Pending answer: is wan2gp ever coming back? |
| `unet/Wan2.1_14B_VACE-Q4_K_M.gguf` | 11 GB | Pending answer: do you still invoke `wan22_vace.py` manually? |
| `models/llm/Jackrong/Qwopus3.5-27B-v3-Q6_K.gguf` | 22 GB | Pending answer: is v3 next-up for Ollama, or abandoned? |

## Current NVMe state (top consumers, 2026-05-04)

```
746G /mnt/ai-storage/models                # 92% of NVMe
 31G /mnt/ai-storage/training              # Lucy v5/v6 training outputs
9.2G /mnt/ai-storage/analysis-env
7.4G /mnt/ai-storage/chatterbox-env
3.5G /mnt/ai-storage/outputs
```

**HOT models added in last 24h** (not migration candidates — these stay):
- Wan 2.2 I2V Q6_K HighNoise + LowNoise (24 GB)
- DreamID-V (~12.5 GB) — new face-substitute pipeline
- Lucy v6 Flux LoRA + Lucy Wan22 v5 LoRAs
- FusionX, Lightx2v I2V LoRAs
- Wan 2.1 T2V 1.3B (12 GB) — purpose unconfirmed; flagged as a future cold candidate
- SAM2/SAM2.1, GFPGAN, insightface buffalo_l, hyperswap, inswapper

**Active reader on NVMe right now (lsof -p of ComfyUI PID):**
```
mem  /mnt/ai-storage/models/comfyui/unet/Wan2.2-T2V-A14B-HighNoise-Q4_K_M.gguf
```
That is the cinema-reels-v1 autonomous campaign's currently-loaded T2V model. None of the Tier-1 candidates are held by ComfyUI.

## The migration script

**Path:** `/home/xadmin/services/storage-migration/migrate-tier1.sh`

**Modes:**
```
./migrate-tier1.sh                                    # dry-run (default)
./migrate-tier1.sh --execute                          # real run
./migrate-tier1.sh --execute --include-veto-delete    # also delete the veto file (already gone)
./migrate-tier1.sh --rollback log/tier1-<ts>.jsonl    # undo a prior run
./migrate-tier1.sh --execute --allow-during-training  # bypass training-active guard
```

**Per-item pipeline:**
1. sha256 source (with `nice -n 19 ionice -c3` if ComfyUI is RAM-hot >5 GB OR wan22-training is running)
2. cp/rsync source → destination on RAID
3. sha256 dest, abort + clean if mismatch
4. `lsof` re-check immediately before swap (catches any process that opened the file mid-copy)
5. `mv src src.tomb` (atomic rename)
6. `ln -s dst tmplink && mv -T tmplink src` (atomic replace — no ENOENT window for readers)
7. `rm src.tomb`
8. JSONL manifest entry: `{op, kind, label, src, dst, size, sha256, status:"completed", started_at, completed_at}`

**Hardened against:**
- `set -e` killing the loop on per-item failure (each item runs in a check-rc-explicitly block)
- Concurrent runs (`flock -n /tmp/migrate-tier1.lock`)
- Symlink swap race (atomic `mv -T` instead of `ln -s` over existing path)
- I/O competition with cinema-reels-v1 campaign (auto-throttle via ComfyUI RSS check)
- Lost partial state (src always intact until sha verify; tomb is restored on any failure between phases)

**Manifest + log:** `/home/xadmin/services/storage-migration/log/tier1-<UTC-ts>.{jsonl,log}`

**Rollback:** the script reads any prior manifest, walks completed entries in LIFO order, removes the symlink, and `mv`s the dst back to src. Verified clean in dry-run.

**Dry-run output (verified clean on 2026-05-04T14:18Z):**
```
preflight: 4 items planned, 1 skipped (veto absent), 0 absent. Total bytes to move: 46GB
preflight: /mnt/storage has 5.5TB free; need 51GB. OK.
move-dir: llm-HauhauCS                   → /mnt/storage/models/llm-cold/HauhauCS
move-file: hunyuan_video_720             → /mnt/storage/models/comfyui-cold/diffusion_models/...
move-dir: lipsync-latentsync             → /mnt/storage/models/comfyui-cold/lipsync/latentsync
move-file: seedvr2_3b_fp16               → /mnt/storage/models/comfyui-cold/SEEDVR2/...
summary: done=4 fail=0 skip=1
```

## Phased execution plan (the elegant pattern)

**Phase 1 — Move + symlink (run the script):**
- Atomic. Reversible. Zero downtime.
- Symlink at original NVMe path resolves transparently for any caller that uses filename-based loaders (ComfyUI, wan2gp, all ComfyUI custom nodes).
- Net: 46 GB freed, NVMe drops from 92% → ~87%.

**Phase 2 — Reference cleanup (lazy, optional for Tier 1):**
- Tier 1 has zero active runtime callers. Nothing to fix.
- Documented residual references (kept for future-self):
  - `videogen-scripts/overnight-upgrade.sh:193,739` references `hunyuan_video_720_cfgdistill_fp8_e4m3fn.safetensors` as a download target. If the upgrade script is re-run, it would re-download to NVMe. Pre-emptive fix: edit overnight-upgrade.sh to either remove the hunyuan download row or point its `MODELS=` at `/mnt/storage/models/comfyui-cold/`. Five-minute edit; safe to defer.
  - `wan2gp/Wan2GP/defaults/hunyuan*.json` — wan2gp service dead. If you ever revive it, point its model dir at the cold location.
  - `ComfyUI-SeedVR2_VideoUpscaler/src/utils/model_registry.py:39` knows about `seedvr2_ema_3b_fp16.safetensors` as a valid registry entry. `DEFAULT_DIT` is the 7B fp8 (which we don't have local), and all our scripts hardcode the 7B. Leave the registry alone — it's reference data.
  - All `archive/*.{sh,py}` — by definition archive, no live invocation.

**Phase 3 — Symlink removal (housekeeping, far-future):**
- After Phase 2 verifies no references reach via the old path, `rm` the symlinks.
- For Tier 1: optional. The symlinks are tombstones costing zero runtime overhead.

**For future Tier 2 / when you revisit:** the elegant Phase 2 endgame is to extend ComfyUI's `extra_model_paths.yaml` to add `/mnt/storage/models/comfyui-cold/` as a second model search root. Once that's wired, all migration symlinks across both tiers can be removed in a single sweep — ComfyUI will resolve filenames against both NVMe and RAID natively. That's the cleanest long-term steady state.

## Open questions for Loc (do not block Tier 1; needed for Tier 2)

1. Is wan2gp ever coming back? (governs LTX 2.3 nvfp4 fate, ~21 GB)
2. Do you still invoke `wan22_vace.py` manually, or has it been superseded? (governs Wan 2.1 VACE, ~11 GB)
3. Is Jackrong v3 next-up for Ollama import, or abandoned? (governs ~22 GB)

## Recommended sequence (no action taken)

1. Read this doc; verify the Tier-1 list still matches your current understanding.
2. Run the migration: `bash /home/xadmin/services/storage-migration/migrate-tier1.sh --execute`. ETA 25-35 min real time. Can run during cinema-reels campaign (auto-throttled).
3. Verify post-run: `find -L /mnt/ai-storage/models -type l -ls` enumerates the migrated symlinks. `df -h /mnt/ai-storage` shows ~46 GB freed.
4. (Optional) answer the 3 open Tier-2 questions and request a Tier-2 plan.

## What this doc does NOT do

- Touch any file
- Run the script
- Make any GPU/system change
- Replace your judgment — the audit is thorough but you know your stack

## Surfaces that were grepped during the audit (so a reviewer can re-check independently)

- `/home/xadmin/services/comfyui/ComfyUI/custom_nodes/*/` (READMEs, configs, source)
- `/home/xadmin/services/comfyui/ComfyUI/.venv/lib/python3.12/site-packages/comfyui_workflow_templates_*/templates/`
- `/home/xadmin/services/openmontage/OpenMontage/`
- `/home/xadmin/services/wan2gp/Wan2GP/`
- `/home/xadmin/services/forge-daemon/forge/`
- `/home/xadmin/services/wan-lucy-{train-launcher,orchestrator}.sh`
- `/home/xadmin/services/musubi-tuner/`
- `/home/xadmin/services/livesync-cli/data/30-Projects/lucy/recipes/*.json`
- `/home/xadmin/.openclaw/` and `/home/xadmin/.config/`
- `/etc/systemd/system/{comfyui,ollama,ollama-cpu,wan2gp,mnemos}.service`
- `/home/xadmin/videogen-scripts/` (live + archive)
- Live process state: `lsof -p <comfyui-pid>`, `pgrep`, `ps -o cmd`
- Vault project-logs in last 36h: `cinematic-video-ltai`, `studio-grade-content-pipeline`, `civitai-creator-deconstruction`, `lucy`, `qwen36-uncensored-stack`, `cinema-reels-v1` campaign

## Audit history

- 2026-05-02 23:14 EDT: First audit (over-optimistic: claimed 210 GB safe; actually 62 GB)
- 2026-05-02 23:18 EDT: Deep re-audit (corrected to 62 GB; identified 3 false-positives I'd missed: live training process, Lucy LTX recipe, wan2gp handler)
- 2026-05-02 23:18 EDT: Script written + adversarial review + 7 bug fixes applied
- 2026-05-04 10:18 EDT: Fresh 24h re-audit (NVMe pressure increased to 92%; all 9 cold candidates remain cold; one bash bug found in earlier lsof verification; nicewrap broadened to ComfyUI-hot detection)

---

## Phase 3 — Ollama cold blob migration (EXECUTED 2026-05-16)

**Executed by:** hermes-g66 (session 20260516-lt-ai-nvme-ollama-cold-migration)
**What:** 10 cold Ollama model blobs (~162 GB) moved from nvme0n1 root to RAID0 via symlink
**Pattern:** copy → SHA256 verify → atomic symlink swap → tombstone delete
**Risk:** Zero — all 10 models verified not referenced by any active service (forge-daemon, videogen-watch, cinema-reels, content-engine)

### Cold Ollama models migrated

| Model | Blob size | Last used |
|---|---|---|
| qwen3:32b | 18.8GB | Apr 8 |
| qwen2.5:32b | 18.5GB | Apr 8 |
| mistral-small3.1:24b | 14.4GB | Apr 9 |
| devstral:24b | 13.3GB | Apr 9 |
| hf.co/Jackrong/Qwen3.5-27B-Claude-4.6-Opus-Reasoning-Distilled-v2-GGUF:Q6_K | 21.4GB | Apr 14 |
| atlas-reasoner:q4km | 15.4GB | Apr 19 |
| gemma4-heretic:31b | 20.3GB | Apr 30 |
| mistral-small-heretic:24b | 15.6GB | Apr 30 |
| qwen3.6-uncensored:27b | 16.2GB | Apr 29 |
| nemotron-nano-uncensored:9b | 6.1GB | Apr 29 |

### Active Ollama models (DO NOT MOVE)

- `qwen3.6-claude47:35b-a3b` — videogen-watch rewrite
- `user-v4/joycaption-beta:latest` — forge captioning
- `qwen2.5vl:7b` — forge critic technical_review
- `qwen2.5vl:32b` — forge critic + cinema-reels VLM scoring
- `qwen2.5:3b-instruct` — forge ghost text
- `deephermes3-tools:8b` — videogen-watch tags

### Script

**Path:** `scripts/migrate-ollama-cold.sh` (same directory as this README)

### Post-migration state

- nvme0n1 (root): 76% — 155GB active Ollama blobs remain
- RAID0: +162GB cold Ollama blobs at `/mnt/storage/models/ollama/blobs/`
- Tombstones (166GB .tomb.bak) deleted after symlink verification

---

## Phase 4 — Jackrong Qwopus GGUF migration (EXECUTED 2026-05-16)

**Source:** `/mnt/ai-storage/models/llm/Jackrong/` (22 GB Qwopus3.5-27B-v3-Q6_K.gguf + mmproj.gguf)
**Dest:** `/mnt/storage/models/llm/Jackrong/`
**SHA256:** `e1b73db27ce15a3adfd727ea4972803243c384683bec459eef015ba3c2647c70` — verified match
**Result:** nvme1n1 78% → 75%

Note: This was a HuggingFace GGUF format model, not imported to Ollama, not referenced by any active service.

---

## Storage state (post all migrations, 2026-05-16)

| Drive | Mount | Before | After |
|---|---|---|---|
| nvme0n1 (root) | `/` | 76% | 76%* |
| nvme1n1 | `/mnt/ai-storage` | 78% | 75% |
| RAID0 | `/mnt/storage` | 24% | ~27% |

*nvme0n1 freed 162GB cold blobs + deleted 166GB tombstones = net same percentage but cleaner internal state

## Still not migrated (pending decision)

| Item | Size | Why |
|---|---|---|
| wan22-training/ | 65GB | May still be read by training process; pending confirmation |
| ComfyUI models (entire /mnt/ai-storage/models/comfyui/) | 503GB | Workflow files reference paths directly; would break autonomous campaigns |
| ltx-2.3-* checkpoints | 49GB | wan2gp dead but config is live tooling; pending decision |
| Wan2.1 VACE | 11GB | Pending: does Loc still use wan22_vace.py manually? |

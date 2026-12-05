# Qwen4-35B-A3B on Strix Halo — Local Bench Plan

**Goal:** a blog article (in English) — a *field report* on how
Qwen4-35B-A3B (UD-Q6_K_XL) behaves on a Strix Halo APU machine.
No cross-model comparison; the story is "the new Qwen4 MoE meets my
hardware, here is what happens".

## Machine & software

- Strix Halo APU (Radeon 8060S iGPU, gfx1151), unified LPDDR5X.
  **NOTE:** Windows sees only ~47.6 GB total RAM (machine spec says
  96 GB) — likely a BIOS/UMA carve-out for the iGPU. Confirm before
  writing the hardware section of the article.
- llama.cpp **Vulkan** build: `C:\Users\Zakaria\llama\` (llama-bench,
  llama-server, llama-perplexity, llama-mtmd-cli).
- Model: `D:\models\qwen4-35b-a3b\UD-Q6_K_XL\` (2-way split GGUF).
- Production config (what the script reproduces):
  `--load-mode mmap --lazy-mode on -ot per_layer_token_embd=CPU`
  (20B n-gram embedding table kept on CPU/SSD), `--spec-type draft-mtp
  --spec-draft-n-max 2` (MTP speculative decoding), `-ngl 99 -fa on`,
  128K context, port 8085.

## Phases

| # | Phase | Tool | Output |
|---|-------|------|--------|
| 1 | Stop llama-server (clean machine) | orchestrator | — |
| 2 | Speed matrix: prefill sweep 512→32K + tg128, then pure tg512 | llama-bench (Vulkan), r=3, seed 42 | `results/bench-main.json`, `results/bench-tg512.json` |
| 3 | MTP A/B: decode probe ×3 with draft-mtp server, ×3 without | native `/completion`, server-side timings | `results/mtp-on.json`, `results/mtp-off.json` |
| 4a | Reasoning-effort matrix: off/low/high/xhigh × 2 prompts (math + debug) | `/v1/chat/completions` top-level `reasoning_effort` | `results/reasoning.json` |
| 4b | Needle-in-haystack: ~8K / ~32K / ~100K tokens, synthetic filler, codeword `ZEBRA-7741-QUOKKA` at midpoint, effort=low | `/v1/chat/completions` | `results/needle.json` |
| 5 | Restart production server (with MTP) | orchestrator | server back on :8085 |

**v2 (later, separate):** agentic canary task suite (6–8 tasks with
hidden pytest tests), multimodal probe via `llama-mtmd-cli`,
ROCm-vs-Vulkan comparison (needs a ROCm llama-bench build).

## How to run

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\workspace\playground\qwen4-strix-bench\scripts\run-bench.ps1
```

- The script **stops llama-server** → Qwen (the assistant running this
  session) goes silent. Expected. It restarts the server at the end.
- **Do not chat with Qwen while the script runs** (bandwidth contention).
- Estimated runtime: **45–90 min** unattended.
- Switches: `-SkipSpeed -SkipMtp -SkipReasoning -SkipNeedle -NoRestart`.
- Escape hatch if the server ends up stopped:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\workspace\playground\qwen4-strix-bench\scripts\restart-server.ps1
```

- For the cleanest numbers: close Firefox / IntelliJ before running
  (unified memory = shared bandwidth).
- Full transcript lands in `results/logs/run-*.log`.

## Why these choices

- **llama-bench has no MTP flags** in this build → MTP is measured
  through llama-server A/B instead (more realistic anyway).
- **Reasoning effort** is passed as the OpenAI top-level parameter;
  the chat template caps confirm `supports_reasoning_effort` with
  levels `low/high/xhigh` (+ `off` handled by the template). Verified
  live: `off` → 3 completion tokens, default → reasoning_content present.
- **Needle at ~100K** (not the full 131K) leaves room for generation
  inside the 128K context window; real prompt size is logged from
  `usage.prompt_tokens`.
- Needle uses `reasoning_effort=low` so latency measures retrieval,
  not deliberation. Noted in the article.

## Article skeleton (English)

1. Hook — Qwen4-35B-A3B shipped Dec 4 2026; 35B-A3B MoE on an APU.
2. Setup & the config choices that matter (lazy PLE on CPU, MTP draft).
3. Speed: prefill/decode tables + charts; how speed scales with context.
4. MTP: what does speculative decoding actually buy on unified memory?
5. The verbosity question: reasoning-effort matrix (tokens, chars,
   latency) — "Artificial Analysis says 175M tokens; here's local truth".
6. Long context: needle results 8K → 100K.
7. Verdict & who should run this model on an APU.

Figures via the `blog-article` skill (branded charts from the JSON).
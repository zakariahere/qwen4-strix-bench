# qwen4-strix-bench

![Qwen4-35B-A3B on a Strix Halo APU](docs/img/cover.png)

These are local benchmarks of **[Qwen4-35B-A3B](https://huggingface.co/Qwen/Qwen4-35B-A3B)** (UD-Q6_K_XL GGUF) on an AMD **Strix Halo** APU, run with llama.cpp's **Vulkan** backend. The suite measures:

- prefill and decode speed
- MTP speculative decoding, on against off
- the `reasoning_effort` levels
- long-context needle-in-a-haystack retrieval

This is a field report on one model on one machine. It does not compare models. All numbers below were measured on **5 December 2026**, the day after the model's release. Raw data is in [`results/`](results/).

## TL;DR

| Metric | Result |
|---|---|
| Prefill peak (`llama-bench`, pp2048) | **920 tok/s** |
| Decode (`llama-bench`, tg512) | **41.5 tok/s** |
| Decode with MTP draft (`llama-server`) | **56.3 tok/s** (+37% over 41.2) |
| Longest needle found | **74,543 tokens**, 176 s end to end |
| Full suite runtime | ~16 min |

## Setup

| | |
|---|---|
| CPU / GPU | AMD Ryzen AI MAX+ 395 / Radeon 8060S iGPU (gfx1151) |
| Memory | 96 GB LPDDR5X unified. Windows sees 47.6 GB because 48 GB is reserved for the iGPU. |
| OS | Windows 11 |
| Inference | llama.cpp, Vulkan backend, build `a274a3948` (12992) |
| Model | Qwen4-35B-A3B UD-Q6_K_XL, 2 GGUF splits, 52.2 GB, 56.4B params as `llama-bench` counts them |

The model card describes the model as *"35B with 3B activated, plus 20B n-gram embedding and 2B MTP"*. That is why the parameter count reaches 56.4B, and it explains the two flags that matter most:

- `-ot per_layer_token_embd=CPU` with `--lazy-mode on` and `--load-mode mmap` keeps the 20B n-gram lookup table out of GPU memory. The model reads only a few rows of it per token.
- `--spec-type draft-mtp --spec-draft-n-max 2` uses the model's own MTP layer as the speculative draft, so a separate draft model is not necessary.

Production server config, which the suite reproduces:

```powershell
llama-server.exe -m Qwen4-35B-A3B-UD-Q6_K_XL-00001-of-00002.gguf --alias qwen4-35b-a3b `
  --load-mode mmap --lazy-mode on -ot per_layer_token_embd=CPU `
  -ngl 99 -fa on --jinja -c 131072 -np 1 `
  --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0 `
  --spec-type draft-mtp --spec-draft-n-max 2 --host 127.0.0.1 --port 8085
```

The sampling values are the model card's thinking-mode recommendation.

## Results

### 1. Prefill and decode

![Prefill throughput](docs/img/prefill.png)

`llama-bench` used Vulkan, `-ngl 99 -fa on`, f16 KV cache and 3 repetitions. Source: [`bench-main.json`](results/bench-main.json) and [`bench-tg512.json`](results/bench-tg512.json).

| Test | tok/s | ± |
|---|---:|---:|
| pp512 | 784.3 | 55.6 |
| pp2048 | **919.7** | 2.7 |
| pp8192 | 882.6 | 15.2 |
| pp32768 | 707.7 | 1.8 |
| tg128 | 42.7 | 0.3 |
| tg512 | 41.5 | 0.4 |

From pp2K to pp32K, prefill drops only 23%. Of the model's 40 layers, 30 are Gated DeltaNet linear attention and only 10 use sparse full attention, which is probably why the drop is small.

### 2. MTP speculative decoding

![MTP A/B](docs/img/mtp.png)

Each run generates 256 tokens through the native `/completion` endpoint at temperature 0, without prompt caching. Speeds are the server's own timings. Source: [`mtp-on.json`](results/mtp-on.json) and [`mtp-off.json`](results/mtp-off.json).

| | run 1 | run 2 | run 3 | mean |
|---|---:|---:|---:|---:|
| MTP off | 39.5 | 41.9 | 42.1 | **41.2** |
| MTP on (`draft-mtp`, n-max 2) | 54.0 | 54.1 | 60.7 | **56.3** |

This is the best case: a counting prompt at temperature 0 is very predictable. The effort matrix below ran at temperature 0.6 with MTP on and still got 43–53 tok/s end to end, prefill included.

### 3. `reasoning_effort` matrix

![Reasoning effort](docs/img/reasoning-effort.png)

The matrix sends 2 prompts (a math problem and a Python debugging task) at each of the levels `off / low / high / xhigh`. It uses `/v1/chat/completions` with `max_tokens` 2000 and temperature 0.6. Source: [`reasoning.json`](results/reasoning.json).

| Effort | math tokens | math wall | debug tokens | debug wall |
|---|---:|---:|---:|---:|
| off | 501 | 9.8 s | 288 | 5.9 s |
| low | 544 | 11.1 s | 1022 | 23.9 s |
| high (default) | 957 | 18.0 s | 1478 | 30.9 s |
| xhigh | 864 | 18.1 s | 1537 | 32.8 s |

On the debug prompt, going from `low` to `high` adds about 45% more tokens, and going from `high` to `xhigh` adds 4%. Each cell is a single run, so read these as trends, not rankings.

### 4. Needle in a haystack

The test puts the codeword `ZEBRA-7741-QUOKKA` at the midpoint of synthetic filler and asks for it with `reasoning_effort=low`. Source: [`needle.json`](results/needle.json) and [`needle-8k-rerun.json`](results/needle-8k-rerun.json).

| Target | Real prompt tokens | Found | Prefill tok/s | Wall |
|---|---:|:---:|---:|---:|
| ~8K | 6,210 | ✅ (re-run) | 663 | 10.7 s |
| ~32K | 24,477 | ✅ | 596 | 41.7 s |
| ~100K | 74,543 | ✅ | 426 | 176.3 s |

- The first ~8K attempt returned `ZEBRA-774` with `finish_reason: length`. The original 64-token budget was too small, because the model reasons before it answers even at `low`. The re-run with `--max-tokens 256` answered correctly in 32 tokens. 256 is now the default.
- The prompts came out smaller than the targets because the filler tokenizes at about 5.3 characters per token, not the 4 the script estimates. The real size comes from `usage.prompt_tokens`.
- This is an easy test (one needle in repetitive filler). It shows that 75K-token contexts work on this hardware. It does not show how well the model reasons over long real documents.

## Repository layout

```
PLAN.md                  test plan and design decisions
scripts/
  run-bench.ps1          orchestrator: stops the server, runs all phases, restarts the server
  restart-server.ps1     restarts the production llama-server (MTP on) on :8085
  api_tests.py           stdlib-only HTTP probes: mtp | reasoning | needle
results/                 raw JSON output from the run above
docs/img/                charts rendered from results/
```

## Running it

You need the llama.cpp Vulkan binaries and Python 3 on PATH. Paths to the model and binaries are hard-coded at the top of the two `.ps1` scripts, so edit them for your machine. Then run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\run-bench.ps1
```

- Switches: `-SkipSpeed -SkipMtp -SkipReasoning -SkipNeedle -NoRestart`. `-NoRestart` leaves the server stopped at the end.
- The script **stops any running `llama-server`** and restarts the production config at the end.
- For cleaner numbers, close other heavy applications. On unified memory they share bandwidth with the GPU. The published run had a browser and an IDE open.

The probes can also run on their own against any OpenAI-compatible llama-server:

```powershell
$env:BENCH_BASE='http://127.0.0.1:8085'; python .\scripts\api_tests.py needle --sizes 8192,32768 --out needle.json
```

## Caveats

- One machine, one quantization, one run of the suite. Firefox and IntelliJ were open during the run.
- The light-blue prefill bars come from `llama-server` with a 128K context during the needle test. They show a trend and are not directly comparable to the `llama-bench` rows.
- I did not measure quality. Qwen's launch benchmarks are on the [model card](https://huggingface.co/Qwen/Qwen4-35B-A3B).
- This `llama-bench` build rejects `-c` and `--seed`. On an invalid flag it prints its help and exits instead of failing, so the script no longer passes them.

## Next

- An agentic canary suite: 6–8 coding tasks with hidden pytest checks (`tasks/`)
- A multimodal probe with `llama-mtmd-cli`
- ROCm against Vulkan on the same GGUF

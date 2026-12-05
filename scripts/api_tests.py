#!/usr/bin/env python3
"""API probes for the Qwen4-35B-A3B Strix Halo bench. Stdlib only.

Subcommands:
  mtp        decode-speed probe against the native /completion endpoint
  reasoning  reasoning_effort matrix (off/low/high/xhigh) x task prompts
  needle     needle-in-haystack long-context probe

Writes a JSON report to --out. Env: BENCH_BASE (default http://127.0.0.1:8085),
BENCH_MODEL (default qwen4-35b-a3b).
"""
import argparse
import json
import os
import random
import sys
import time
import urllib.error
import urllib.request

BASE = os.environ.get("BENCH_BASE", "http://127.0.0.1:8085")
MODEL = os.environ.get("BENCH_MODEL", "qwen4-35b-a3b")
TIMEOUT = 1800


def post(path, payload):
    req = urllib.request.Request(
        BASE + path,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )
    t0 = time.perf_counter()
    with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    return data, time.perf_counter() - t0


# ---------------------------------------------------------------- mtp

def cmd_mtp(args):
    prompt = "Count from 1 to 300, one number per line. Do not stop early."
    runs = []
    for i in range(args.runs):
        payload = {
            "prompt": prompt,
            "n_predict": args.n_predict,
            "cache_prompt": False,
            "temperature": 0.0,
            "stream": False,
        }
        d, wall = post("/completion", payload)
        tim = d.get("timings") or {}
        pred_n = tim.get("predicted_n")
        pred_ms = tim.get("predicted_ms")
        server_tps = None
        if pred_n and pred_ms:
            server_tps = pred_n / (pred_ms / 1000.0)
        n_gen = pred_n or args.n_predict
        row = {
            "run": i + 1,
            "wall_s": round(wall, 2),
            "tokens_generated": n_gen,
            "prompt_tokens": tim.get("prompt_n"),
            "server_tok_s": round(server_tps, 2) if server_tps else None,
            "wall_tok_s": round(n_gen / wall, 2) if wall > 0 else None,
        }
        runs.append(row)
        shown = row["server_tok_s"] or row["wall_tok_s"]
        print("  run %d/%d: %s tok/s (wall %.1fs)" % (i + 1, args.runs, shown, wall), flush=True)
    return {"endpoint": "/completion", "n_predict": args.n_predict, "runs": runs}


# ---------------------------------------------------------- reasoning

REASONING_PROMPTS = [
    {
        "id": "math",
        "content": (
            "Find all real solutions of x^3 - 6x^2 + 11x - 6 = 0, then "
            "compute the sum of the cubes of those solutions. Show your work."
        ),
    },
    {
        "id": "debug",
        "content": (
            "This Python function must return the second largest value in a "
            "list, handling duplicates correctly. Find the bug and provide "
            "the corrected function:\n\n"
            "def second_largest(xs):\n"
            "    xs.sort()\n"
            "    return xs[-1]"
        ),
    },
]


def _chat(payload):
    """POST chat completions; fall back to chat_template_kwargs if the
    top-level reasoning_effort parameter is rejected."""
    try:
        return post("/v1/chat/completions", payload)
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", "replace")
        sys.stderr.write("  top-level reasoning_effort rejected (%s): %s\n" % (e.code, body[:200]))
        if e.code not in (400, 422, 500):
            raise
        if "reasoning_effort" not in body and "enable_thinking" not in body:
            raise
        payload = dict(payload)
        payload.pop("reasoning_effort", None)
        effort = payload.pop("_effort_for_fallback")
        payload["chat_template_kwargs"] = {
            "reasoning_effort": effort,
            "enable_thinking": effort != "off",
        }
        return post("/v1/chat/completions", payload)


def cmd_reasoning(args):
    results = []
    for effort in ["off", "low", "high", "xhigh"]:
        for p in REASONING_PROMPTS:
            payload = {
                "model": MODEL,
                "messages": [{"role": "user", "content": p["content"]}],
                "reasoning_effort": effort,
                "_effort_for_fallback": effort,
                "max_tokens": args.max_tokens,
                "temperature": 0.6,
                "seed": 42,
            }
            t0 = time.perf_counter()
            d, _ = _chat(payload)
            wall = time.perf_counter() - t0
            payload.pop("_effort_for_fallback", None)
            choice = d["choices"][0]
            msg = choice["message"]
            usage = d.get("usage") or {}
            comp = usage.get("completion_tokens") or 0
            row = {
                "effort": effort,
                "prompt": p["id"],
                "completion_tokens": comp,
                "reasoning_chars": len(msg.get("reasoning_content") or ""),
                "content_chars": len(msg.get("content") or ""),
                "finish_reason": choice.get("finish_reason"),
                "wall_s": round(wall, 2),
                "tok_s": round(comp / wall, 2) if wall > 0 and comp else None,
            }
            results.append(row)
            print("  %-5s %-5s: %4d tok, %5d reasoning chars, %6.1fs" % (
                effort, p["id"], comp, row["reasoning_chars"], wall), flush=True)
    return {"results": results, "max_tokens": args.max_tokens}


# ------------------------------------------------------------- needle

WORD_BANK = (
    "the quick brown fox jumps over a lazy dog while data flows through "
    "silent servers in a cold room numbers align and records settle into "
    "place each ledger entry carries a small weight in the grand archive "
    "of everything observed and measured by patient machines"
).split()

NEEDLE = "The secret access codeword for Report 42 is ZEBRA-7741-QUOKKA."
NEEDLE_Q = (
    "According to the document above, what is the secret access codeword "
    "for Report 42? Reply with only the codeword, nothing else."
)


def build_haystack(n_tokens):
    rng = random.Random(42)
    target_chars = int(n_tokens * 4.0)  # ~4 chars/token estimate; real size logged from usage
    parts = []
    total = 0
    while total < target_chars:
        n_words = rng.randint(8, 15)
        sent = " ".join(rng.choice(WORD_BANK) for _ in range(n_words)) + "."
        parts.append(sent)
        total += len(sent) + 1
    text = " ".join(parts)
    mid = len(text) // 2
    boundary = text.find(". ", mid)
    if boundary == -1:
        boundary = mid
    return text[: boundary + 2] + NEEDLE + " " + text[boundary + 2:]


def cmd_needle(args):
    results = []
    for size in args.sizes:
        hay = build_haystack(size)
        doc = "DOCUMENT:\n%s\nEND OF DOCUMENT\n\n%s" % (hay, NEEDLE_Q)
        payload = {
            "model": MODEL,
            "messages": [{"role": "user", "content": doc}],
            "reasoning_effort": "low",
            "max_tokens": args.max_tokens,
            "temperature": 0.0,
            "seed": 42,
            "cache_prompt": False,
        }
        d, wall = post("/v1/chat/completions", payload)
        usage = d.get("usage") or {}
        content = ((d["choices"][0]["message"].get("content")) or "").strip()
        low = content.lower()
        hit = ("zebra" in low) and ("7741" in low)
        row = {
            "target_tokens": size,
            "prompt_tokens": usage.get("prompt_tokens"),
            "exact_match": hit,
            "answer": content[:80],
            "completion_tokens": usage.get("completion_tokens"),
            "finish_reason": d["choices"][0].get("finish_reason"),
            "wall_s": round(wall, 2),
            "timings": d.get("timings"),
        }
        results.append(row)
        print("  ~%d tok (real %s): match=%s in %.1fs" % (
            size, usage.get("prompt_tokens"), hit, wall), flush=True)
    return {"results": results, "needle": NEEDLE, "max_tokens": args.max_tokens}


# ---------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd")
    sub.required = True

    m = sub.add_parser("mtp", help="decode-speed probe via native /completion")
    m.add_argument("--runs", type=int, default=3)
    m.add_argument("--n-predict", type=int, default=256)

    r = sub.add_parser("reasoning", help="reasoning_effort matrix")
    r.add_argument("--max-tokens", type=int, default=2000)

    n = sub.add_parser("needle", help="needle-in-haystack")
    n.add_argument("--max-tokens", type=int, default=256,
                   help="budget incl. reasoning; 64 truncated answers at effort=low")
    n.add_argument("--sizes", default="8192,32768,100000",
                   help="comma-separated approximate token sizes")

    for sp in (m, r, n):
        sp.add_argument("--out", required=True, help="output JSON path")

    args = ap.parse_args()
    if args.cmd == "mtp":
        report = cmd_mtp(args)
    elif args.cmd == "reasoning":
        report = cmd_reasoning(args)
    else:
        args.sizes = [int(s) for s in args.sizes.split(",")]
        report = cmd_needle(args)

    report["meta"] = {
        "base": BASE,
        "model": MODEL,
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S"),
        "python": sys.version.split()[0],
    }
    out_dir = os.path.dirname(os.path.abspath(args.out))
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)
    with open(args.out, "w", encoding="utf-8") as f:
        json.dump(report, f, indent=2)
    print("wrote %s" % args.out, flush=True)


if __name__ == "__main__":
    main()
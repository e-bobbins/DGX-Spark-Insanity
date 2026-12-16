# spark-kit-3

Turn a DGX Spark (or any GPU Linux box) into an OpenAI-compatible LLM server
for a lab. One command per machine. Secrets and firewalls handled for you.

## Quick start

On the node that will be the hub, run:

```bash
git clone https://github.com/e-bobbins/DGX-Spark-Insanity
cd DGX-Spark-Insanity/spark-kits/spark-kit-3
sudo ./infrastructure/deploy.sh
```

The script asks a handful of questions (it accepts the default for most of
them), then installs everything. When it finishes, you have one endpoint
on `http://<this-ip>:4000/v1` that speaks the OpenAI API. Call it with the
master key, which lives in `secrets/litellm_master_key.txt` on the hub.

## What am I installing?

Three containers:

- **vLLM** actually runs the model on the GPU.
- **LiteLLM** is the front door. Your tools and notebooks talk to it; it
  forwards requests to whichever machine has the model.
- **Postgres** keeps track of keys and usage for LiteLLM.

On the hub machine all three run together. Other machines run only vLLM and
hand their GPU to the lab through the hub. Plain network + firewalls between
them; nothing exotic.

```
┌─────────────────────────────────────────────┐
│                    Lab LAN                  │
│                                             │
│  ┌──────────────┐        ┌──────────────┐   │
│  │   Hub Node   │        │  Worker Node │   │
│  │  (spark-01)  │        │  (spark-02)  │   │
│  │              │        │              │   │
│  │ ┌──────────┐ │        │ ┌──────────┐ │   │
│  │ │ LiteLLM  │ │◄──────►│ │  vLLM    │ │   │
│  │ │  :4000   │ │        │ │  :8000   │ │   │
│  │ └──────────┘ │        │ └──────────┘ │   │
│  │ ┌──────────┐ │        │              │   │
│  │ │ Postgres │ │        │              │   │
│  │ │  :5432   │ │        │              │   │
│  │ └──────────┘ │        └──────────────┘   │
│  └──────────────┘                            │
│         ▲                                    │
│         │                                    │
│    Clients (10.0.0.0/24)                     │
└─────────────────────────────────────────────┘
```

## Deploy a node

```bash
sudo ./infrastructure/deploy.sh
```

Answer the prompts:

1. **Node IP.** It detects this; press Enter to accept.
2. **Role.** Pick `1` (hub + model) for the first machine, `3` (model only)
   for the rest. Default is `1`.
3. **Client subnets** (hub only). Which IP ranges may talk to the endpoint,
   space-separated, e.g. `10.0.0.0/24`. Press Enter to take what is in
   `inventory.yaml`.
4. **Node ID.** Enter gives you one generated from the IP.
5. **Model recipe.** Enter gives the default, `qwen3.6-35b-a3b-nvfp4`.
6. **Confirm.**

The first run on a node pulls a ~8.5 GB image and downloads the model, so
budget several minutes to an hour depending on your pipe. The script waits
with you and says so while it waits.

Already deployed here and just want to restart what's installed?

```bash
sudo ./infrastructure/deploy.sh --restart-services
```

That skips every prompt: it reads this node's role and model from
`inventory.yaml` and re-applies using the secrets already on disk.

## Connect your second machine's key to the hub

After you deploy any machine that runs a model, the hub needs that
machine's API key before it can route to it. On the hub:

```bash
sudo ./infrastructure/deploy.sh --sync-keys
```

It copies the key over SSH, wire, and restarts LiteLLM. Re-run it whenever
you add or re-key a worker. Every worker gets its own key, so one leak
doesn't unlock the whole lab.

If you only have one node, skip this entirely.

## Use it

```bash
export KEY=$(sudo cat secrets/litellm_master_key.txt)
curl http://<hub-ip>:4000/v1/chat/completions \
  -H "Authorization: Bearer $KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"qwen3.6-35b-a3b-nvfp4","messages":[{"role":"user","content":"hello"}]}'
```

Any OpenAI client works the same way: base URL + key + model name.

## Issue keys to real users

The master key is for admins. End users (students) get virtual keys scoped
to one model alias with optional rate budgets — free LiteLLM core:

```bash
# Simple key, default model from inventory:
./scripts/issue-key.sh --user student-01

# Key limited to the coder model, 30 requests/min, 200k tokens/min, $10 cap:
./scripts/issue-key.sh --user student-02 --models "qwen3.6-35b-a3b-nvfp4" \
    --rpm 30 --tpm 200000 --max-budget 10.0 --duration 90d
```

Requests for any other model alias are rejected (and hidden) for that key.
The admin UI (master key) manages revocation and shows per-key usage and
cached-token ratios.

## Check that everything works

```bash
./scripts/verify.sh
```

Reports pass/fail per check: containers up, firewall rules, secret file
permissions, and that the endpoint rejects requests without a key. It never
prints secret values, so the output is safe to paste into a ticket.

## Benchmark the lab

```bash
./scripts/benchmark.sh --base-url http://<hub-ip>:4000 --api-key sk-...
```

Runs three scenarios (single, medium, slam — rising concurrency and prompt
size) against the gateway and gives a verdict per scenario:

- **PASS** — within thresholds.
- **DEGRADED** — outside thresholds but nothing failed; a triage hint points
  at the likely knob.
- **FAIL** — errors, timeouts, or hung requests.

Each run writes a machine-readable JSON artifact under `benchmark-results/`,
so numbers can be compared across driver, recipe or config changes. The
benchmark also confirms prefix caching is still on at the endpoint; a silent
regression there is the single biggest agentic-load performance loss
(see the Models section).

## Terminal UX

All kit scripts share one visual language, `scripts/lib-ui.sh`. It renders
in two modes, chosen automatically:

- **TTY** — installer-style: section banner, step checklist with ok / fail /
  skip marks, indented detail lines, and a bottom status line with spinner
  and elapsed time for long waits (model pulls, health checks).
- **Plain** — quiet log polish: no ANSI escapes, timestamps kept, fixed-width
  step prefixes like `[03/09]`, so piped output, CI logs and benchmark
  artifacts stay machine-readable.

Plain mode is forced when stdout is not a TTY, when `NO_COLOR` is set, when
`TERM=dumb`, or explicitly with `UI_PLAIN=1`.

See the whole visual language without deploying anything:

```bash
./scripts/lib-ui.sh --demo      # or: make demo
```

## Experimental features (explicitly NOT verified yet)

Everything in the standard deploy is configuration we have either verified
or inherited from known-good practice. One feature is **source-verified but
NOT hardware-verified**, and it is off unless you opt in:

- **Session affinity** — pins a user's session to one worker node so the
  node's prefix cache stays warm across their turns (~45–60 s of prefill
  skipped per turn for a 100K-token coding-agent context). LiteLLM
  implements this as a router pre-call check; it is proven against plain
  HTTP endpoints in litellm#47482, but nobody has run it on this kit.

To test it:

1. Set in `inventory.yaml`:

   ```yaml
   lab:
     gateway:
       experimental_session_affinity: true
   ```

2. Redeploy the hub. The generated `generated/litellm-config.yaml` will
   contain `optional_pre_call_checks: [session_affinity]` under
   `router_settings` (plus `allowed_fails: 0` — a failing node repins
   immediately instead of retrying into a dead pin).
3. Run the verification script from a machine that can reach the LiteLLM
   port AND each worker's vLLM port directly (run it ON the hub for the
   vLLM metrics to be reachable):

   ```bash
   ./scripts/test-experimental.sh --base-url http://<hub-ip>:4000
   ```

4. Record the output. **PASS on every check = promote the feature** (and
   flip this doc). **FAIL = fall back**: set the flag to `false`, redeploy —
   plain round-robin routing remains fully functional. Never leave it
   enabled with a failing verification.

Claude Code, Codex and OpenCode send session headers automatically; no
client configuration is needed for affinity. Requests without a session ID
round-robin as usual.

## Undo it

```bash
sudo ./scripts/rollback.sh --yes
```

Stops and removes this node's containers and firewall rules. Other nodes
keep running. Your secrets stay on disk for a redeploy. Deleting the node's
Postgres data is part of a hub rollback, which is worth knowing before you
run it.

## Models

The default model is set in a reviewed, small file,
`recipes/qwen3.6-35b-a3b-nvfp4.yaml`: which checkpoint to load, context
length, parser settings, memory share, concurrency. To serve a different
model, copy a recipe, edit the values, and pick the new name at the recipe
prompt. You never edit deploy scripts to add a model.

`gpu_memory_utilization`. The default recipe also pins
`--enable-prefix-caching` explicitly: vLLM v1 has it on by default, but the
pin means a future vLLM bump or default flip cannot silently disable the
single biggest lever for agentic load (turn 2+ skips re-prefill of the whole
context). `verify.sh` and `benchmark.sh` both check it stayed on.

## When something breaks

- **deploy.sh stopped partway.** Just run it again. It reuses secrets and
  cleans up after interrupted starts. `--restart-services` skips prompts.
- **Container won't get healthy.** Look at the logs:
  `docker logs -f litellm-proxy` or `docker logs -f vllm-<node-id>`. A vLLM
  container that is still downloading the model is normal.
- **Client gets 401.** Key missing from the request, or the hub doesn't
  have the worker's key yet. Run `--sync-keys` on the hub.
- **Can't reach the endpoint from a client machine.** The client's subnet
  must be in the firewall allow list from step 3 of the hub deploy.
- Everything here assumes Ubuntu-style hosts with `ufw` and Docker.

---

# Reference

The rest of this file is background. Nothing below should be needed for a
normal deployment.

### Layout

```
inventory.yaml                one file listing every node, role, IP, model
infrastructure/deploy.sh      the only deploy entry point
infrastructure/docker-compose.hub.yml   hub containers (LiteLLM + Postgres)
scripts/verify.sh             pass/fail checks, secrets never printed
scripts/benchmark.sh          verdict-based load benchmark, JSON artifacts
scripts/issue-key.sh          issue scoped virtual keys for real users
scripts/test-experimental.sh  hardware verification for opt-in features
scripts/lib-ui.sh             shared terminal UX layer (see: --demo)
scripts/rollback.sh           per-node teardown
recipes/                      per-model serving flags (reviewed files)
generated/                    written by deploy.sh, never edit by hand
secrets/                      written by deploy.sh, gitignored, never commit
tests/run-tests.sh            offline checks: shellcheck + config generation
```

`deploy.sh` records each node it deploys into `inventory.yaml`. To rebuild
the lab on paper, read that one file.

More background (bug history from the earlier kits, the full spec/story
mapping, security-standards table) lives in [EXTENDED.md](EXTENDED.md).

### Security model

- Containers run as a dedicated `llm-svc` service user, `no-new-privileges`
  set, no Docker socket mounted.
- Incoming traffic is denied by default. vLLM accepts connections only from
  the hub's IP, so the model nodes are invisible to the rest of the LAN.
  LiteLLM's port is reachable only from the client subnets you listed.
- Secrets are generated on the node that uses them with `openssl rand`,
  written to mode-600 files in `secrets/`, and never leave that node except
  the over-SSH copy during `--sync-keys`.
- The LiteLLM master key has the `sk-` prefix LiteLLM requires.
- Outgoing traffic stays open so image and model pulls work.

### Two deploy modes

| | `sudo ./infrastructure/deploy.sh` | `--non-sudo` |
|---|---|---|
| Service user | `llm-svc` | your user |
| Firewall | configured | not configured |
| vLLM port binding | node IP only | 0.0.0.0 (all interfaces) |
| Intended for | production | throwaway tests |

### NFS model cache

Off by default (`lab.nfs.enabled` in `inventory.yaml`). When on, the hub
exports `export_path` with `root_squash`, restricted to the client subnets,
and workers try to mount it read-only and point `HF_HUB_CACHE` there, so a
model downloads once for the whole lab instead of once per node. If the
mount fails, each worker downloads independently and deployment continues.

### Images

Pinned in one place at the top of `infrastructure/deploy.sh` and passed to
compose through the env file:

- vLLM: `vllm/vllm-openai:cu130-nightly` — the upstream image on the
  CUDA-13 track, which matches the 580.x driver family DGX Spark ships.
  This is the path the vLLM project's own DGX Spark guide and NVIDIA's
  official playbook use. The NGC images (`nvcr.io/nvidia/vllm:*`) target
  newer driver branches — measured on real Sparks, `26.04-py3` demands
  driver 595.58 and `26.10-py3` demands 615.71, so both crash-loop on the
  stock 580 driver ("compatibility mode is UNAVAILABLE"). Plain
  `:nightly` is a moving target and specific nightlies have broken on
  driver 580. The current default is digest-pinned:
  `vllm/vllm-openai@sha256:3dbe092e...` (the exact cu130-nightly validated
  on driver 580.178.04); re-validate a new digest on driver upgrades.
  The deployment probes the pinned image against the actual driver after
  pull and fails with the exact required version, so a wrong tag can
  never crash-loop silently.
- LiteLLM: `ghcr.io/berriai/litellm:v1.83.7-stable`
- Postgres: `pgvector/pgvector:pg17` (a superset of plain Postgres, kept so
  a stage-2 feature can adopt it without migration)

### Driver baseline

Container vLLM images pin a *minimum host driver branch*. DGX Spark (GB10)
ships the 580.x series (R580 branch, floor 580.65 — the first branch of
CUDA 13); image builds on newer CUDA (NGC `26.04-py3` and later) demand
newer drivers and abort at startup — before the GPU is touched — with a
"compatibility mode is UNAVAILABLE" crash-loop when the host is older and
CUDA forward compatibility cannot initialize.
Keep an eye on the NVIDIA vLLM release notes: the "Known Issues" section of
each release states these platform quirks, including that
`vllm serve` over-allocates on unified-memory platforms (Spark/Jetson)
unless `--gpu-memory-utilization` is lowered — our default recipe uses 0.6
(0.4 is the measured never-OOM value on this box, 0.8 OOMs under
concurrency).

The kit enforces this before deploying a worker: it reads the driver from
`nvidia-smi` and fails fast — naming the image and the baseline it needs —
when the host driver is too old. The baseline lives in `MIN_DRIVER_VERSION`
in `infrastructure/deploy.sh`.

How to upgrade the driver on the Spark (DGX OS, needs a reboot):

```bash
sudo apt update
sudo apt install --only-upgrade nvidia-driver  # or: sudo apt full-upgrade
sudo reboot
nvidia-smi   # confirm the new version
```

If you would rather not upgrade, keep recipes pinned to images whose
`min_driver` your fleet already meets. That is the reproducibility rule:

- Every recipe may declare `vllm_image` (the image tag that model is
  validated against) and `min_driver` (the host driver floor for it).
  Fields omitted fall back to the kit defaults.
- When adding a model, record the image/version pair that actually served
  it in the recipe. The deploy then reproduces it on any Spark meeting
  that driver floor, and refuses to half-deploy on one that doesn't.
- A mismatch `min_driver: "615.71"` with a `580.x` host fails the worker
  deploy with the README pointer, rather than crash-looping for hours. The
  check runs per-worker; a hub already deployed on the same node stays up.
### Known limitations

- Worker key sync is manual (`--sync-keys`) by design; no automation.
- The vLLM image is digest-pinned; the LiteLLM/Postgres pins are version
  tags. Digest pinning there is pending.
- vLLM serving profiles (standard chat vs agentic flag sets) are a single
  recipe value today; profile support is tracked in the issues.
- Redeploy recreates containers and vLLM re-downloads the model unless the
  NFS cache is enabled. A per-node host-path model cache landed with the
  driver-baseline work; NFS remains optional.
- Stage 2 work (monitoring dashboards, TLS, automated student keys) is not
  started. See issue #1.

### Tests

```bash
./tests/run-tests.sh        # or: make test
```

Runs shellcheck over every script and exercises the LiteLLM config
generation against a vendored stub, no Docker needed. The scripts fetch
their own pinned `yq` (`mikefarah/yq`) on first run if a usable copy is not
installed. Runtime behavior needs
a real node; `scripts/verify.sh` is the check there.

# Inkling 2 Mini on RTX Spark — native TensorFold engine

**English** · [简体中文](README.zh-CN.md)

by **edisonchan** · [repository](https://github.com/edisonchan/Inkling-2-Mini-NVFP4-RTX-Spark)

## TL;DR

Run Thinking Machines' **Inkling 2 Mini** (26.4B MoE, 3.4B active) on a single
**NVIDIA RTX Spark** machine (GB10, `sm_121`, 128 GB unified memory) running
**Windows 11 ARM64** -- no Docker, no WSL, no Linux container. The [latest
release](https://github.com/edisonchan/Inkling-2-Mini-NVFP4-RTX-Spark/releases)
ships a **prebuilt** engine: download, unzip, double-click the menu -- no Zig,
nvcc or MSVC needed on your box. Or build it natively (`aarch64-windows`) from
source. Either way it serves an OpenAI-compatible API. For RTX Spark owners who
don't want to run Linux to use their box.

This repository is the Windows 11 ARM64 migration of the TensorFold recipe by
[MiaAI-Lab](https://github.com/MiaAI-Lab)
([`Inkling-2-Mini-DGX-Spark-TensorFold`](https://github.com/MiaAI-Lab/Inkling-2-Mini-DGX-Spark-TensorFold)),
maintained as
[`edisonchan/Inkling-2-Mini-NVFP4-RTX-Spark`](https://github.com/edisonchan/Inkling-2-Mini-NVFP4-RTX-Spark).
The Windows-side patches, scripts and measurements here are original work of this
repository; every upstream is credited below and in [CREDITS.md](CREDITS.md).

## Quick start

An NVIDIA RTX Spark machine on Windows 11 ARM64 -- verified on an **ASUS ProArt
GR1X** -- PowerShell 5.1 or 7 (stock is enough).

**Prebuilt (recommended).** Grab `Inkling-2-Mini-NVFP4-RTX-Spark-2026.12.03.zip`
from the [latest
release](https://github.com/edisonchan/Inkling-2-Mini-NVFP4-RTX-Spark/releases)
and unzip it anywhere **outside** Program Files. The zip holds one folder named
`Inkling-2-Mini-NVFP4-RTX-Spark`; everything the app writes (state, logs, caches)
stays in `work\` inside that folder. Nothing is written to your user profile.
The engine exe, its CUDA kernels and the JPEG/WebP decoders are in the box --
nothing to compile. Then:

```
menu.bat          # double-click. or run menu.ps1 / menu.bat <args> from a console
```

First run, in menu order:

- **12** -- download the models (~18 GiB checkpoint + ~1 GiB DFlash2; detects what
  is on disk and resumes; probes huggingface.co / hf-mirror.com / modelscope.cn
  and picks the fastest reachable)
- **1** -- start

The checkpoint carries the vision tower, so **12** is the only download needed for
images. The JPEG/WebP decoders are already deployed in the zip at
`dist\native\lib\turbojpeg.dll` and `dist\native\lib\webpdecoder.dll`, so **10/11
are not part of the prebuilt first run**.

**From source.** Clone this repo and add the toolchain steps first:

- **6** -- check the toolchain (Zig 0.17, nvcc, MSVC ARM64, git, curl, python)
- **7** -- download the installers; run them, then re-check with 6
- **8** -- build the engine (patches + zig build, a few minutes)
- **10** -- `Download (Vision)`: fetch the libjpeg-turbo 3.1.4.1 and libwebp 1.6.0
  source tarballs, then **11** -- `Build (Vision)`: `zig cc` builds and deploys
  `turbojpeg.dll` and `webpdecoder.dll` into `dist\native\lib\`
- **12** -- models, **1** -- start

The two tracks are independent: **6/7/8** are the TensorFold toolchain and
engine; **10/11** are only the vision decoders. **10** downloads source into
`.build\codecs\`; **11** compiles and deploys the DLLs, it does not download.

Then verify:

```powershell
curl.exe http://127.0.0.1:8888/health
# {"status":"ok"}

curl.exe -s http://127.0.0.1:8888/v1/chat/completions -H "Content-Type: application/json" -d '{\"model\":\"Inkling-2-Mini\",\"messages\":[{\"role\":\"user\",\"content\":\"Say OK\"}],\"max_tokens\":8}'
```

Layout: the project folder is self-contained except for the weights, which default
to a sibling `models\` directory (`D:\llm\models\Inkling-2-Mini` when the project
lives in `D:\llm\Inkling-2-Mini-NVFP4-RTX-Spark`). `.env.example` in the zip is the
template; copy it to `.env` and set `MODEL_DIR`, `DRAFTER_DIR`, and `ZIG` (source
builds only). Leave the two model paths unset to accept the sibling-directory
default. Pick any drive or folder you like -- if a configured drive is missing,
the scripts name the setting to change instead of failing as a missing download.
PNG input needs no decoder; JPEG/WebP load the two DLLs above on first use.

### Vision dependency sources

| Item | Download (menu **10**) | Build + deploy (menu **11**) |
|---|---|---|
| libjpeg-turbo 3.1.4.1 | `https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/3.1.4.1/libjpeg-turbo-3.1.4.1.tar.gz` | `dist\native\lib\turbojpeg.dll` |
| libwebp 1.6.0 | `https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.6.0.tar.gz` | `dist\native\lib\webpdecoder.dll` |

Both tarballs land in `.build\codecs\`. Scripts also accept `VISION_TURBOJPEG_URL`
and `VISION_WEBP_URL` in `.env` for mirrors. The prebuilt zip needs none of this.

## Operations

| Command | What it does |
|---|---|
| `menu.bat` | interactive menu: start/stop/restart, status, deps check, downloads, builds |
| `menu.bat -Action <name> [-Force]` | run one action scripted; `-Force` skips the y/N gate |
| `start.ps1 [restart] [flags...]` | start (or restart); extra flags go to `tensorfold-native serve` and win |
| `stop.ps1 [-KeepEnv]` | stop by pid file, verified against this repo's exe; `-KeepEnv` keeps the session env |

Actions: `start`, `stop`, `restart`, `status`, `setup`, `deps-tf`, `download-tf`,
`build-tf`, `deps-vision`, `download-vision`, `build-vision`, `download-model`.

Settings live in `.env` or the environment, read fresh every run (the scripts wipe
their own names from the session first, so a stale `MODEL_DIR` from another project
can't leak in; `TF_KEEP_ENV=1` opts out). Common knobs: `PORT` (8888), `CONTEXT`
(262144), `PARALLEL` (4), `KV_DTYPE` (fp8), `DRAFTS`/`DRAFTER` (1 / dflash2),
`VISION` (1). Examples:

```powershell
$env:CONTEXT=131072; .\start.ps1 restart   # shorter window, more memory for streams/cache
$env:DRAFTS=0;      .\start.ps1 restart    # no drafter
menu.bat -Action status                    # pid, health, port
```

Notes: one GPU workload at a time -- a second server on the box gets a port/memory
refusal, not a crash. Logs: `%LOCALAPPDATA%\tensorfold-inkling2\logs`. Another
TensorFold deployment (same exe name, different folder) is never stopped by these
scripts.

## Highlights

- **Native, not emulated**: engine compiled on-box with Zig 0.17 + nvcc (`sm_121`) +
  MSVC ARM64. Patches 0001-0049 (from the Linux recipe) apply as-is; **0050** swaps
  four Linux-only libc calls for their Win32 API counterparts so the engine
  compiles and serves on `aarch64-windows`; **0051** rewrote the weight-load pass
  (reader pool overlaps disk reads and H2D copies): 61.3 s -> 14.5 s to serving.
- **Numbers on an ASUS ProArt GR1X** (see Performance): prefill 5.2K-8.1K tok/s
  across 1K-128K prompts; decode up to 173.9 tok/s aggregate at 4 concurrent
  streams with DFlash2 drafts (123.9 tok/s single-stream on code); 262,144-token
  window, fp8 KV cache.
- **One menu owns the whole lifecycle**: toolchain, sources, decoders, models,
  engine -- every action idempotent, resumable (downloads resume, builds skip when
  the digest matches), gated by y/N confirmation.
- **Vision + structured output**: native JPEG/WebP/PNG through `inkling2_vision`;
  grammar-constrained decoding via `tfgrammar.dll` built from the same tree.

## Performance

Every number below was measured on an **ASUS ProArt GR1X** (NVIDIA RTX Spark,
GB10, `sm_121`, Windows 11 ARM64) with this repo's build (patches
`0001`-`0051`) and the upstream checkpoint
(`thinkingmachines/Inkling-2-Mini`, revision `7a67ae23`), measured 2026-12-02/03. Means are
arithmetic; ranges are min→max. Not controlled benchmarks.

**Model load -- 14.5 s to serving**: staged O_DIRECT read of the 18.6 GiB
checkpoint at ~3.9 GiB/s, expert packing on the GPU (981 ms), 24 attention layers
(2.2 s), vision tower and DFlash2 drafter. Patch 0051 took this from 61.3 s.

### Prefill (3-run mean)

| prompt tokens | prefill tok/s | TTFT |
|---:|---:|---:|
| 1,024 | 6,051 | 0.34 s |
| 2,048 | 8,125 | 0.47 s |
| 4,096 | 8,089 | 0.73 s |
| 8,192 | 7,492 | 1.31 s |
| 16,384 | 7,180 | 2.50 s |
| 32,768 | 6,896 | 4.97 s |
| 65,536 | 6,194 | 10.80 s |
| 131,072 | 5,159 | 25.63 s |

### Decode (sparkDash, 400 tokens, `top_k 20`, DFlash2 -- aggregate tok/s at 1-4 concurrent streams)

| Scenario | ×1 | ×2 | ×3 | ×4 |
|---|---|---|---|---|
| Prose · temp 0.7 · thinking on | 79.4 | 110.9 | 140.9 | 166.7 |
| Code · temp 0 · thinking off | 123.9 | 161.9 | 163.3 | 173.9 |

## Credits

- **[MiaAI-Lab](https://github.com/MiaAI-Lab)** -- [`Inkling-2-Mini-DGX-Spark-TensorFold`](https://github.com/MiaAI-Lab/Inkling-2-Mini-DGX-Spark-TensorFold), the Linux container recipe this repository migrates to Windows 11 ARM64, including patches 0001-0049 (Apache-2.0). Patches 0050/0051 are original work of this repository (0050 builds on the recipe's Linux-side patches).
- **[Jürgen Schmied](https://github.com/jschmied)** -- the Inkling 2 Mini CUDA engine, contributed to TensorFold as PR #4441; [TensorFold](https://github.com/jschmied/TensorFold) itself by its contributors.
- **knapcio** -- ideas behind patches 0031-0037 and 0042. **plotarmordev** -- PRs #6/#7 (patches 0029-0030).
- **incoai** -- [Inkling-2-Mini-DFlash2](https://huggingface.co/incoai/Inkling-2-Mini-DFlash2) drafter (revision `4f9088ea`).
- **[Thinking Machines](https://thinkingmachines.ai)** -- the Inkling 2 Mini model.
- Toolchains this build leans on: Zig, NVIDIA CUDA, MSVC, libjpeg-turbo, libwebp, xgrammar.

Full attribution: [CREDITS.md](CREDITS.md).

## License

**Apache-2.0** ([LICENSE](LICENSE)) -- the licence of the MiaAI-Lab recipe this
repository extends; the Windows-side patches, scripts and docs here are released
under the same terms. The pinned TensorFold engine build carries its own license
files ([NOTICE](NOTICE)). Third-party binary dependencies (libjpeg-turbo,
libwebp, xgrammar) keep their own licences, reproduced in
[licenses/THIRD_PARTY_LICENSES.txt](licenses/THIRD_PARTY_LICENSES.txt).
Model weights are not redistributed and not licensed
here: `thinkingmachines/Inkling-2-Mini` is subject to Thinking Machines'
[model terms and Model Acceptable Use Policy](https://thinkingmachines.ai/model-acceptable-use-policy/),
and `incoai/Inkling-2-Mini-DFlash2` is Apache-2.0. Check those before serving
anything publicly.

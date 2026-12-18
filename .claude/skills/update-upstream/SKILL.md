---
name: update-upstream
description: Update this NOLAI Ollama fork to the latest upstream Ollama release, bump llama.cpp to the latest release tag, and rebase/verify the NOLAI llama.cpp patches in llama/compat. Use when asked to "update ollama", "sync with upstream", "merge the new ollama release", "bump llama.cpp", or "check our patches still apply".
---

# Update upstream Ollama + llama.cpp, keep NOLAI patches working

This repo is a fork of `ollama/ollama` (remote `original`; our own is `origin`).
Updates follow the same pattern every time (see commits `f63a18f2a` merge and
`0802a57c1` llama bump for examples):

1. **Merge commit**: `Merge tag 'vX.Y.Z'` from `original`.
2. **llama.cpp bump commit**: `llama: update llama.cpp to bNNNNN`, which
   changes `LLAMA_CPP_VERSION` and regenerates `llama/compat/*.patch`.

Helper script (all paths absolute, run from repo root):
`.claude/skills/update-upstream/rebase-llama-patches.sh` with
`latest | start | export | check`. Run it without args for usage.

## What the patches are

`llama/compat/*.patch` are applied in `LC_ALL=C` filename order by
`cmake/apply-git-patches.cmake` during CMake configure:

| File | Owner | What |
|---|---|---|
| `0001-drm-vram-detection.patch` | NOLAI | CUDA/ROCm VRAM via DRM sysfs |
| `0002-rpc-parallel-connect.patch` | NOLAI | connect to RPC workers in parallel |
| `0003-rpc-multithreaded-server.patch` | NOLAI | per-connection rpc-server threads, MSG_MORE |
| `0004-parallel-rpc-tensor-upload.patch` | NOLAI | parallel tensor upload in model loader |
| `0005-rpc-diagnose-invalid-data-ptr.patch` | NOLAI | better error for bad data pointers |
| `0006-rpc-serialize-backend-compute.patch` | NOLAI | per-backend compute mutex in rpc-server |
| `0007-mtmd-ffprobe-4-compat.patch` | NOLAI | video helper works with ffprobe 4.4 |
| `001-llama-cpp-hooks.patch` | **upstream Ollama** | compat-layer call sites; sorts *after* 0001–0007 |

The list can change, so always `ls llama/compat/` and trust that over this
table. A NOLAI patch is one whose history in `git log -- <file>` has no
upstream (`original/main`) commit.

Do **not** trust `build/_deps/llama_cpp-src` or `llama/vendor/`: they are
often stale relative to `LLAMA_CPP_VERSION`. The script always fetches fresh.

## Known quirks of this machine/repo (learned on real runs)

- **Go is not on PATH.** Use `export PATH=$HOME/sdk/go1.25.3/bin:$PATH` (it
  auto-downloads the toolchain `go.mod` asks for). CMake's Go step needs it too.
- **Run Go package lists in bash**, not zsh: zsh doesn't word-split `$(go list ...)`.
- **`ml/backend/ggml/ggml/src/ggml-rpc` is an orphaned NOLAI package** that has
  not compiled since upstream #16031 removed the CGO engines. Nothing imports
  it. Build with `go build $(go list ./... | grep -v ml/backend/ggml)` and don't
  treat its failure as a merge regression.
- **This machine is a live RPC worker**: `/usr/lib/ollama/rocm_v7_2/llama-rpc-server`
  listens on port 50053. Never stop it or bind that port; use e.g. 50153 for tests.
- **ROCm is built with Docker here, never on the host** (the host has no HIP
  CMake package, so `cmake --preset rocm_*` fails at configure; that is expected).
  The team's build: `docker build --target rocm7-final -t ollama:rocm7-gfx1151 -f Dockerfile .`
  During an update, build under a different tag (e.g. `ollama:rocm7-gfx1151-<llama tag>`) so the
  tag the live worker setup uses isn't replaced before the user decides. This is the
  real compile check for 0001 (`ggml-cuda.cu` under HIP). It builds every ROCm arch,
  so it takes long: run it in the background.
- No models in `~/.ollama` and no ffmpeg by default, so smoke tests usually
  need a model pull and approval from the user first.

## Procedure

Use a scratch directory for work trees (call it `$W`; use the session
scratchpad). Never push, and don't merge into `main` if the tree is dirty.

### 0. Preflight
- `git status` must be clean; branch off `main`: `git switch -c update/<new-version>`.
- `git fetch original --tags` and `git fetch origin`.
- Note the current state: `PRE=$(git rev-parse HEAD)`, `OLD_LLAMA=$(cat LLAMA_CPP_VERSION)`.
- Latest Ollama release: `git tag -l 'v*' | grep -v -- '-rc' | sort -V | tail -1`.
  Already merged? Check with `git merge-base --is-ancestor <tag> HEAD`. If so, skip step 1.
- Latest llama.cpp: `rebase-llama-patches.sh latest`.

### 1. Merge upstream Ollama
- `git merge --no-ff <tag> -m "Merge tag '<tag>'"`.
- Resolve conflicts **hunk by hunk**. Never `git checkout --theirs/--ours` a
  whole non-patch file: that also throws away the other side's non-conflicting
  hunks (this once dropped the NOLAI `rocm7-final` stage from the Dockerfile).
  To redo a bad resolution: `git checkout -m <file>`.
- Typical hotspots: `README.md` (keep the NOLAI sections),
  `llm/llama_server.go`, `server/sched.go`, `cmd/cmd.go` (RPC / `ollama ps`
  additions), `openai/` (video_url), `Dockerfile` (ffmpeg, ROCm).
  Keep both sides' intent. Don't drop NOLAI features to make the conflict go away.
- **`LLAMA_CPP_VERSION`**: take upstream's value in the merge (`UP_LLAMA`).
- **`llama/compat/*.patch` conflicts**: for the upstream-owned `001-*.patch`
  take upstream's version (`git checkout --theirs`). For NOLAI patches keep
  ours. Step 2 regenerates them anyway.
- `go build ./... && go vet ./llm/... ./server/... ./cmd/...` before committing the merge.

### 2. Choose the llama.cpp target
`NEW_LLAMA` = the newer of `UP_LLAMA` and `latest`, by default `latest`.
If the user only wants upstream's pin, use `UP_LLAMA`. Going past upstream's
pin is normal for this fork (b13085 was).

### 3. Rebase the NOLAI patches
```sh
S=.claude/skills/update-upstream/rebase-llama-patches.sh
$S start "$OLD_LLAMA" "$NEW_LLAMA" "$PRE" "$W/rebase"
```
This rebuilds the old patch stack as commits on `$OLD_LLAMA` (using the
patches as they were at `$PRE`), then `git rebase`s it onto `$NEW_LLAMA`. So
conflicts are real 3-way merges with markers, not `.rej` files.

On conflict (exit 2):
- Read the upstream change first: `git -C $W/rebase diff refs/tags/$OLD_LLAMA refs/tags/$NEW_LLAMA -- <file>`
  shows what upstream changed around our hunk. The clone is shallow, so `git log` has no upstream history.
- Re-apply the *intent* of the patch to the new code. Read the patch's
  previous commit messages (`git log -- llama/compat/<patch>`) for what it is
  for. If upstream now does the same thing (e.g. upstream shipped the
  HELLO cache flag that 0003 used to add), drop that part. If upstream fully
  covers the patch, `git rebase --skip` and record why.
- `git -C $W/rebase add -A && git -C $W/rebase rebase --continue`.
- Watch for **semantic** breakage even without conflicts: a renamed function
  our patch still calls, a lock our patch takes around code that moved, a new
  code path (e.g. a new RPC command or transport) that bypasses our change.
  For each NOLAI patch, skim `git -C $W/rebase show <commit>` against the new
  surrounding code.

**Upstream-owned `001-*.patch`**: if the merge brought a new version of it
(it changed between `$PRE` and `HEAD`), that version was written for clean
`UP_LLAMA`. After export, overwrite the rebased 001 with the merged one
(`git checkout HEAD -- llama/compat/001-*.patch`), then run `check`. If it
fails only because 0004 touched the same file, refresh its context and leave
its content unchanged. If `NEW_LLAMA != UP_LLAMA`, keep the rebased one but
make sure every hunk from upstream's new version is in it.

### 4. Export and verify the patches apply
```sh
$S export "$W/rebase" llama/compat
$S check "$NEW_LLAMA" llama/compat "$W/check"
echo "$NEW_LLAMA" > LLAMA_CPP_VERSION
```
If `export` reports `DROPPED`, `git rm` that patch only if you confirmed it is
upstreamed. Review `git diff llama/compat` and make sure most changes are
offsets/context. Explain every non-context change.

### 5. Build and test
```sh
rm -rf build && cmake -B build . && cmake --build build --parallel 8
go build . && go test ./llm/... ./server/... ./openai/... ./cmd/... ./api/...
```
The full build is the real proof that patches apply and compile, because
configure runs the same applier. Building is slow, so run it in the background.
A CPU build does not compile 0001 (`ggml-cuda.cu`). On this machine, use the Docker
ROCm build from "Known quirks" for that, and confirm the build log shows
`llama/compat: applied` for every patch.

Smoke tests (if a small model is available locally, `ollama list`):
- `./ollama serve` and `ollama run <model> hi` produce output.
- RPC (patches 0002–0006): start `build/lib/ollama/llama-rpc-server --host 127.0.0.1 --port 50053`
  (find it with `find build -name llama-rpc-server`), run `OLLAMA_RPC_SERVERS=127.0.0.1:50053 ./ollama serve`
  (see the README's docker compose section), load a model, and check
  `ollama ps` shows the RPC worker and generation works.
  Run two clients concurrently to exercise 0003/0006.
- Video (0007, only if ffmpeg is installed): send a short clip with a
  `video_url` part to `/v1/chat/completions` on a video-capable model.
If a smoke test can't run (no model, no GPU), say so explicitly. Don't claim it passed.

### 6. RPC protocol version
Compare `RPC_PROTO_MAJOR_VERSION`/`MINOR`/`PATCH` in `ggml/include/ggml-rpc.h`
between the two tags (`git -C $W/rebase diff refs/tags/$OLD_LLAMA refs/tags/$NEW_LLAMA -- ggml/include/ggml-rpc.h`).
If the major changed, say so prominently in the commit and the summary: all RPC
workers and clients must be upgraded together.

### 6b. What's new upstream (highlights for us)
Collect the upstream bug fixes and new features so the report says what the
update actually brings, not just that it merged.
```sh
git log --no-merges --format='%s' <old ollama tag>..<new tag>          # Ollama
gh api "repos/ggml-org/llama.cpp/compare/$OLD_LLAMA...$NEW_LLAMA?per_page=250" \
  --jq '.commits[].commit.message | split("\n")[0]'                    # llama.cpp
```
(The `$W/rebase` clone is shallow, so use `gh api` for llama.cpp history. If
`total_commits` is over 250, page through it or note that the list is partial.)

Don't paste the whole log. Pick the highlights that matter to this fork, about
5–10 bullets per project, each split into **fixes** and **features**:
- **Keep:** ROCm/HIP and AMD (we run gfx1151 Strix Halo, RDNA3.5): RDNA3 kernel
  fixes and speedups, VRAM/memory detection. RPC (`ggml-rpc`, anything our
  0002–0006 patches touch). Model loading/mmap/MoE offload. mtmd/vision/video
  (0007, `video_url`). Ollama server, scheduler, `ollama ps`, OpenAI/Anthropic API
  compatibility, tool calling. New model architectures that run on the llama.cpp
  or Ollama engine. Security fixes. Anything that changes behaviour users notice.
- **Skip:** MLX/Metal/macOS, CUDA-only, Vulkan, SYCL, OpenCL, WebGPU, Hexagon and
  other backends we don't ship, CI, docs, tests, the llama.cpp web UI, `ollama
  launch` integrations, cloud-only models.
- Mention any upstream change that interacts with a NOLAI patch (e.g. a fix in
  code 0003/0006 lock around), even if it looks minor.

Put these highlights in the final report to the user (step 7). Keep them out of
the commit messages: those only describe the merge and the patch refresh.

### 7. Commit
Two commits on the update branch: the merge (step 1) and
`llama: update llama.cpp to $NEW_LLAMA`. The body should list the version
change, one line per patch saying what changed ("context/offset refresh only"
when that's all), and the RPC protocol note. Use the format of `0802a57c1`.
Update `ARCHITECTURE_NOTES.md` / `llama/compat/README.md` if a patch's
target file moved. Don't push. Report to the user what changed (including the
upstream highlights from step 6b), the test results (including anything
skipped), and ask before pushing or merging into `main`.

### 8. Release image (only after the user approves)
Pushing publishes the image to Docker Hub, so ask first and name the exact tags.
After the Docker ROCm build passes and the user agrees to move to it:
```sh
docker image tag ollama:rocm7-gfx1151-<llama tag> ollama:rocm7-gfx1151
docker image tag ollama:rocm7-gfx1151 julianvanderhorst/ollama-framework-desktop:<ollama version, e.g. v0.40.22>
docker push julianvanderhorst/ollama-framework-desktop:<ollama version>
```
History also shows `:latest` (releases) and `:dev` (test builds) being tagged and pushed;
ask which of these to move. If the RPC protocol major changed, remind the user
that every worker and client must switch to the new image together.

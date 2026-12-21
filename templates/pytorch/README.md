## Build Instructions

- To build with the default options, simply run `docker buildx bake`.
- To build a specific target, use `docker buildx bake <target>`.
- To specify the platform, use `docker buildx bake <target> --set <target>.platform=linux/amd64`.

Example:
```bash
docker buildx bake 240-py311-cuda1240-devel-ubuntu2204 --set 240-py311-cuda1240-devel-ubuntu2204.platform=linux/amd64
```

PyTorch 2.12 Docker-in-Docker image matrix:

| Python | CUDA | Ubuntu | Target |
| --- | --- | --- | --- |
| 3.12 | 12.6 | 24.04 | `2120-py312-cuda126-devel-ubuntu2404-dind` |
| 3.12 | 12.8 | 24.04 | `2120-py312-cuda128-devel-ubuntu2404-dind` |
| 3.12 | 13.0.2 | 24.04 | `2120-py312-cuda1302-devel-ubuntu2404-dind` |
| 3.12 | 13.2 | 24.04 | `2120-py312-cuda132-devel-ubuntu2404-dind` |

The PyTorch 2.12.0 DinD targets use `daturaai/dind:0.0.2` as their base so nested Docker runs under Sysbox. The `cuda12.6` and `cuda12.8` tags install PyTorch from the `cu126` wheel index, the `cuda13.0.2` tag installs PyTorch from the `cu130` wheel index, and the `cuda13.2` tag installs PyTorch from the `cu132` wheel index. There is no PyTorch 2.12.0 `cu128` wheel index.

Build all PyTorch 2.12 DinD CUDA images:
```bash
docker buildx bake cuda-dind
```

Build one target:
```bash
docker buildx bake 2120-py312-cuda132-devel-ubuntu2404-dind --set 2120-py312-cuda132-devel-ubuntu2404-dind.platform=linux/amd64
```

The DinD-enabled image is published only with the explicit `-dind` tag. It uses the Datura DinD base image, installs Python/PyTorch/Jupyter, and keeps common developer tools such as `tmux`, `vim`, `nano`, `htop`, `jq`, `rsync`, `lsof`, `net-tools`, `iproute2`, `tree`, `zip`, and `unzip`. Images built from this revision start `containerd` and `dockerd` in the background and run the standard Computenet startup script without waiting for them, so SSH does not wait for them and `docker` inside the pod answers once `dockerd` is ready (`Docker daemon is ready.` in the container log). A command that replaces the default CMD runs only once `dockerd` answers. If `dockerd` or the NVIDIA device setup fails, or `dockerd` does not answer within 30 s, the container exits non-zero and the log shows why. Images published before this revision start `dockerd` first and run the startup script only once it answers, so SSH waits for `dockerd` too. Running nested Docker requires Sysbox on the host:

```bash
docker run -d --rm --runtime=sysbox-runc --name pytorch-dind-test \
  daturaai/pytorch:2.12.0-py3.12-cuda13.2-devel-ubuntu24.04-dind

docker exec pytorch-dind-test docker run --rm hello-world
```

Security note: treat any shell, SSH, or Jupyter access to this image as access to the nested Docker daemon. This image is intended for trusted single-tenant workloads. Do not expose it to untrusted users or multi-tenant notebook workloads.

The nested daemon registers the NVIDIA runtime, but does not make it the default runtime for every child container. Use Docker's GPU flags or the explicit NVIDIA runtime for child containers that need GPU access.

In images built from this revision (earlier ones leave `containerd` to `dockerd`), if `containerd` exits, the entrypoint starts it again after a second, as `dockerd` does for a `containerd` it runs itself; nested containers keep running meanwhile. If `dockerd` exits after it answered (for example, when `/var/lib/docker` is full), the entrypoint starts it again after two seconds, so `docker` comes back once space is free. The nested containers keep running: `live-restore` in `daemon.json` makes the new `dockerd` take them over instead of stopping them. A `dockerd` that you start yourself is kept, and no second one is started (the image has no `service docker` script). With `live-restore` on, `docker swarm init` inside the pod fails: swarm mode does not work with it.

## `-lium1` variants (group `lium`)

| Target | Tag | torch | nvcc |
| --- | --- | --- | --- |
| `2120-py312-cuda1302-devel-ubuntu2404-dind-lium1` | `daturaai/pytorch:2.12.0-py3.12-cuda13.0.2-devel-ubuntu24.04-dind-lium1` | 2.12.0+cu130 | 13.0 |
| `2110-py312-cuda128-devel-ubuntu2404-dind-lium1` | `daturaai/pytorch:2.11.0-py3.12-cuda12.8-devel-ubuntu24.04-dind-lium1` | 2.11.0+cu128 | 12.8 |
| `2120-py312-cuda126-devel-ubuntu2404-dind-lium1` | `daturaai/pytorch:2.12.0-py3.12-cuda12.6-devel-ubuntu24.04-dind-lium1` | 2.12.0+cu126 | 12.6 |

These are the DinD images above plus what a rental is missing on day one. Each is built in two stages: an untagged intermediate from the regular `Dockerfile` (the same arguments as the matching `-dind` target; the 12.8 slot switches to the cu128 wheel index because cu126 wheels have no `sm_100`/`sm_120` kernels and there is no 2.12.x cu128 wheel; the 12.6 slot is for Volta, Pascal and Maxwell, because cu126 is the only wheel index with `sm_70`/`sm_60`/`sm_50` kernels), then `Dockerfile.lium`, which runs `lium/install.sh` once on top:

- a CUDA toolkit matching the wheels (`nvcc`, runtime/driver/NVRTC headers, cuBLAS/cuSPARSE/cuSOLVER/cuRAND/cuFFT dev packages, NVTX, profiler API) from NVIDIA's apt repo, `/usr/local/cuda`, `CUDA_HOME`; static archives other than cudart's are removed;
- `ffmpeg`, `tesseract-ocr`, `git-lfs`, `cmake`, `ninja-build`, `nvtop`, the headless-render libraries Blender needs; `uv`, `huggingface_hub[cli]`, `hf_transfer`;
- `/etc/pip.conf` with `break-system-packages = true` (PEP 668 on Ubuntu 24.04), `constraint = /etc/pip/constraints.txt` and `extra-index-url` set to the PyTorch wheel index of the image's CUDA. The constraints keep torch/torchvision between the image's version and the newest build that index had at build time, and inside that range the index's `+cuXXX` build outranks PyPI's, so `pip install` cannot swap torch for a wheel built against another CUDA, while a package that needs a newer torch (e.g. `pip install vllm`) gets the same-CUDA build instead of backtracking through old releases (`PIP_CONSTRAINT=/dev/null pip install …` bypasses the range once); `uv pip` never reads `pip.conf`, so `/etc/uv/uv.toml` carries the same index and ranges, written from the same list (`uv pip install --no-config …` bypasses it once);
- `/etc/environment` + `/etc/profile.d/lium-env.sh` so SSH sessions (which do not inherit Docker `ENV`) see `PATH` with `/usr/local/cuda/bin`, `CUDA_HOME`, `PIP_BREAK_SYSTEM_PACKAGES=1`, `HF_HOME=/workspace/hf`;
- a short MOTD after the banner (`/etc/profile.d/zzz-lium-tips.sh`) and `lium-gpu-check [--json]`, which reports GPU/driver/torch arch list, whether torch has kernels for this GPU (runs a matmul), nvcc, tools, NVENC, OptiX availability and the `/workspace` vs `/root` filesystems; `/etc/lium-image.json` records what was built.

`libnvoptix.so.1` is deliberately not shipped: it is a driver library that must match the host kernel module and nvidia-container-toolkit mounts it when the host has it (`NVIDIA_DRIVER_CAPABILITIES=all`). Hosts running headless server drivers do not have it; `lium-gpu-check` and the MOTD say so. Note for Blender users: the first OptiX render on a pod JIT-compiles the Cycles kernels for the GPU (measured ~5–6 min at 0 % GPU on H100 and RTX 5090 with Blender 4.2), which looks like a CPU fallback but is not; the CUDA device uses precompiled kernels and starts rendering immediately, and the OptiX cache in `~/.cache/cycles` makes later runs instant.

```bash
docker buildx bake --print lium
docker buildx bake lium
docker run --rm --gpus all daturaai/pytorch:2.12.0-py3.12-cuda13.0.2-devel-ubuntu24.04-dind-lium1 lium-gpu-check
```

The `lium` group is not part of `default`; the tags are opt-in until the backend's `DOCKER_IMAGES` list adopts them.

### arm64: `-lium4` (cuda13.0.2)

`2.12.0-py3.12-cuda13.0.2-devel-ubuntu24.04-dind-lium4` is a list of two images, so GB10 / Grace (arm64) hosts can
run the default template:

- `linux/amd64`: `-lium3`'s amd64 image (`sha256:ee858a1af34966b8406fbb7d6077b941b51af428a61151353cdf47c52cfc3d76`,
  the next default that nodes pre-pull), by digest and unchanged, so an amd64 node that holds it fetches only the new list;
- `linux/arm64`: target `2120-py312-cuda1302-devel-ubuntu2404-dind-lium4-arm64`, built on `daturaai/dind:0.0.4`
  (the first dind with an arm64 image) from the aarch64 `cu130` torch wheels and NVIDIA's `sbsa` CUDA repository.

Never push to a tag that already exists, `-lium4` included: nodes and the validator hold its digest.

```bash
cd templates/pytorch
REPO=daturaai/pytorch; TAG=2.12.0-py3.12-cuda13.0.2-devel-ubuntu24.04-dind-lium4
AMD64=sha256:ee858a1af34966b8406fbb7d6077b941b51af428a61151353cdf47c52cfc3d76   # -lium3's amd64 image
docker manifest inspect "$REPO:$TAG" >/dev/null 2>&1 && { echo "$TAG exists; use the next -liumN"; exit 1; }
BUILDX_BAKE_ENTITLEMENTS_FS=0 docker buildx bake --push 2120-py312-cuda1302-devel-ubuntu2404-dind-lium4-arm64
ARM64=$(docker buildx imagetools inspect "$REPO:$TAG-arm64" --format '{{json .Manifest}}' \
  | python3 -c 'import json,sys; m=json.load(sys.stdin); print(next((d["digest"] for d in m.get("manifests", []) if d.get("platform", {}).get("architecture") == "arm64"), m["digest"]))')
docker manifest create "$REPO:$TAG" "$REPO@$AMD64" "$REPO@$ARM64"
docker manifest push "$REPO:$TAG"
docker buildx imagetools inspect "$REPO:$TAG"   # two platforms; amd64 digest = $AMD64
```

`docker manifest create` writes a Docker manifest list (not an OCI index), as the validator expects.

## Exposed Ports

- 22/tcp (SSH)

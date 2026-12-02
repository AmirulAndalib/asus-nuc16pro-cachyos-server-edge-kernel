# Oracle A1 build helper

The Ubuntu kernel build (`build-cachyos-server.yml`) runs on a GitHub-hosted runner. This
helper, on an Oracle Cloud A1 box in Ashburn (4 Ampere cores, 24 GB, 4 Gbps), speeds it up in
three ways:

- **Cache store.** It keeps the full ccache and lld's ThinLTO module cache. The runner pulls the
  tree as one tar stream before the build and pushes back only the new files after it. This
  replaces GitHub's cache, whose 10 GB per-repo limit made a full build evict itself (0.8% hits
  on 2026-12-02).
- **distcc.** C compiles that miss ccache are shared between the runner's 4 cores and the
  helper's 4. Only ccache misses travel.
- **ThinLTO cache.** Each module's machine code is generated at its final link, which ccache
  never sees; lld reuses it for modules whose bitcode did not change.

Without the `ORACLE_KBUILD_*` secrets, or when the box does not answer, the build runs on the
runner alone with the GitHub cache, as before.

## How it fits together

| Piece | Where | What it does |
|---|---|---|
| `kbuild-helper` container | Oracle host | distccd and clang, pinned to `--target=x86_64-linux-gnu` |
| `/srv/kbuild-cache/<key>` | Oracle host | ccache and ThinLTO trees, one per cache key |
| `kbci` user | Oracle host | the CI key's login; can run only `kbci-gate` |
| `kbci-gate` | Oracle host | allows `ping`, `version`, one distcc session, `cache-get`, `cache-put` |
| `kbci-docker` | Oracle host | the fixed docker calls the gate may make as root (sudoers) |
| `ORACLE_KBUILD_SSH_KEY`, `_HOST`, `_KNOWN_HOSTS` | repo secrets | the CI key, the address, the pinned host key |

Transport is plain ssh on port 22, one multiplexed connection per build. Nothing new is opened
on the host or in the Oracle security list.

## Safety rules

- The helper's clang must print the same version line as the builder's, or the build does not
  use distcc. Both images are `ubuntu:26.04` with the distro clang; re-run `install.sh` after
  Ubuntu moves clang, so the two stay in step.
- The CI key is not the admin key, cannot open a shell, and cannot name paths outside
  `/srv/kbuild-cache`. Whoever holds it could still plant objects in the cache, so it lives only
  in repo secrets, which fork pull requests never receive.
- Watchtower on that host is told to leave the container alone; `install.sh` rebuilds it.

## Install or update

On the Oracle host, as root, from this directory:

```
bash install.sh /path/to/kbci_ed25519.pub
```

It is idempotent: it creates the user, cache directory, sudoers rule and sshd drop-in, rebuilds
the image and replaces the container.

## 2027: CachyOS

The box moves to CachyOS in 2027, and the pacman build on `beta/cachyos` takes over from the
Ubuntu one. Porting this means:

- give the helper a second image based on `cachyos/cachyos-v3` (arm64, or an x86 emulation if
  CachyOS still has no arm64 image) so its clang matches the pacman build's;
- use a separate cache key, since the two toolchains share no objects;
- add the same connect, pull, push and `KBUILD_SSH_DIR` handling to
  `build-cachyos-pacman.yml` and `build-cachyos-pacman.sh`.

The gate and the security model stay as they are.

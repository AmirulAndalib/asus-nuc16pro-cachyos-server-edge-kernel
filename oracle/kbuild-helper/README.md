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
| `kbuild-helper` container | Oracle host | distccd and clang pinned to `--target=x86_64-linux-gnu`; non-root, read-only, no mounts, port 3632 on the host's loopback only |
| `/srv/kbuild-cache/<key>` | Oracle host | ccache and ThinLTO trees, one per cache key, owned by `kbci` |
| `kbci` user | Oracle host | the CI key's login: runs only `kbci-gate`, may tunnel only to 127.0.0.1:3632, no sudo |
| `kbci-gate` | Oracle host | allows `ping`, `version`, `cache-get`, `cache-put` |
| `kbuild-helper-update` timer | Oracle host | every 3 hours, moves the container to the newest LLVM release (`update.sh`) |
| `ORACLE_KBUILD_SSH_KEY`, `_HOST`, `_KNOWN_HOSTS` | repo secrets | the CI key, the address, the pinned host key |

Transport is plain ssh on port 22, one multiplexed connection per build: the cache streams and
a tunnel from the runner's 127.0.0.1:3632 to distccd. The key stays on the runner; the build
container only sees the tunnel. Nothing new is opened on the host or in the Oracle security
list.

## Safety rules

- The helper's clang must print the same version line as the builder's, or the build does not
  use distcc. Both take the newest LLVM release from llvm/llvm-project (x86-64 and arm64 builds
  of one release print the same line), the builder on every run and the helper from its timer.
  The timer verifies the release's sha256, checks the new image's version line, never swaps the
  container while a build is connected, and goes back to the previous image if the new container
  does not stay up.
- The CI key is not the admin key, cannot open a shell, cannot name paths outside
  `/srv/kbuild-cache`, and can tunnel nowhere but distccd. `authorized_keys` is root-owned.
- An upload is unpacked into a fresh directory and refused whole if it holds links or special
  files, so nothing can be planted to steer a later write. `ccache.conf` is never stored or
  served, and the build deletes one before ccache first runs: a cache tree must not be able to
  set `prefix_command` or `compiler`.
- Trust: the helper is part of the build infrastructure, like the runner. Whoever controls it,
  or holds the CI key, could put objects into future kernels through the cache or distcc. The
  key lives only in repo secrets; the workflow runs on dispatch and schedule only, and fork pull
  requests never receive secrets. distcc output was checked byte-identical to a local compile.
- Watchtower on that host is told to leave the container alone; `update.sh` rebuilds it. The
  timer runs root-owned copies in `/usr/local/lib/kbuild-helper`, not a checkout, so a push to
  this repository changes nothing on the host until someone runs `install.sh`.

## Install or update

On the Oracle host, as root, from this directory of a full checkout (`install.sh` picks the LLVM
release with `../../scripts/newest-llvm-release.jq`, the filter the workflow uses):

```
bash install.sh /path/to/kbci_ed25519.pub
```

It is idempotent: it creates the user, cache directory and sshd drop-in, installs ccache on the
host (the gate trims the cache with it, as `kbci`), copies `update.sh` and what it needs to
`/usr/local/lib/kbuild-helper`, enables the timer, and runs `update.sh --force`, which rebuilds
the image, replaces the container and records its clang version in `/etc/kbuild-helper.version`.
Run it again only when a file in this directory changes; LLVM releases are picked up by the
timer:

```
systemctl list-timers kbuild-helper-update.timer
journalctl -u kbuild-helper-update.service
```

## 2027: CachyOS

The box moves to CachyOS in 2027, and the pacman build on `beta/cachyos` takes over from the
Ubuntu one. Porting this means:

- give the helper a second image based on `cachyos/cachyos-v3` (arm64, or an x86 emulation if
  CachyOS still has no arm64 image) so its clang matches the pacman build's;
- use a separate cache key, since the two toolchains share no objects;
- add the same connect, pull, push and `KBUILD_SSH_DIR` handling to
  `build-cachyos-pacman.yml` and `build-cachyos-pacman.sh`.

The gate and the security model stay as they are.

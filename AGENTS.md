# AGENTS.md

Context for AI agents contributing to this repository. Read this before changing
the `Dockerfile` or the CI pipeline.

## What this project is

A single-artifact repository: it produces one container image, `climage`, that
serves as a base environment for CLI coding agents. There is no application
code, no runtime service, and no test framework beyond a shell smoke test. The
`Dockerfile` is the source of truth; everything else exists to lint it, test it,
document it, or ship it.

## Architecture

```
ghcr.io/astral-sh/uv:${UV_VERSION}      ─┐  (binary-only stages)
ghcr.io/astral-sh/ruff:${RUFF_VERSION}  ─┤
golang:${GO_VERSION}-${DEBIAN_SUITE}    ─┤  (conditional stages)
rust:${RUST_VERSION}-${DEBIAN_SUITE}    ─┤
                                         ├─> node:${NODE_VERSION}-${DEBIAN_SUITE}-slim
verified release tarballs               ─┤
apt layer (agent tooling)               ─┘        └─> USER climage, WORKDIR /workspace
```

Five inputs converge on one final stage:

- **Base image** — the official Node.js slim image. It provides the JS runtime,
  npm, and a pre-existing unprivileged `node` user at uid/gid 1000, which the
  build renames to `climage`.
- **Astral binary stages** — `uv` and `ruff` are copied out of Astral's
  distribution images rather than installed with a `curl | sh` script. The
  binaries are static, the version is pinned by tag, and the layers cache
  independently of the apt layer.
- **Language stages** — the official `golang` and `rust` images, copied from
  rather than installed, and selected by a stage alias so a build that does not
  want them never pulls them. Off by default; `full` and `full-argus` enable
  both.
- **Verified release tarballs** — binaries downloaded by pinned release and
  checked by SHA-256 before install: git-lfs, gitleaks, hadolint and actionlint
  in every variant, cargo-audit in the two Rust variants, kubectl, helm, the
  helm-diff plugin and helmfile in both `full` variants, argus in
  `full-argus`. The Antigravity CLI, in every variant, is checked by SHA-512,
  the only digest Google publishes for it.
- **apt layer** — Debian packages for search, media, documents, VCS, build, and
  shell tooling, plus the GitHub CLI from its own apt repository.

### Module responsibilities

| Path | Responsibility |
| --- | --- |
| `Dockerfile` | Image definition. All version pins live here as build args. |
| `scripts/entrypoint.sh` | Baked into the image. Warns on an unwritable workspace, sources an optional `CLIMAGE_INIT` hook, then `exec "$@"`. |
| `scripts/climage-idle.sh` | Baked in as `/usr/local/bin/climage-idle`, the image's `CMD`. Dispatches on stdin: terminal → `bash`, pipe/file → `bash` reading it, neither → `sleep infinity`. |
| `scripts/climage-npx.js` | Baked in as `/usr/local/bin/climage-npx`, which `npx` links to. Runs the pinned `skills` for a plain `npx skills`, and npm's npx for everything else. |
| `tests/smoke.sh` | **Not** baked in — bind-mounted at test time so the image stays free of test assets. Asserts the tool inventory. |
| `Makefile` | The local equivalent of the CI jobs, including the variant matrix (`make test VARIANT=full`, `make test-all`). Keep the two in sync, and keep version pins out of it — see the gotchas. |
| `.github/workflows/ci.yml` | lint + secret scan → build & test → publish by digest → manifest. |

## Key design decisions

**Slim base, explicit package list.** `node:24-bookworm-slim` plus a curated apt
list, rather than the full `node:24` image. The full image bundles tooling we
would have to audit anyway, and the explicit list doubles as documentation of
what the image promises.

**Versions as build args, not literals.** Every upstream version is an `ARG` with
a default. Variant builds (`--build-arg NODE_VERSION=22`) require no Dockerfile
edit, and there is exactly one place to bump.

The base and language tags float within their pins, deliberately.
`NODE_VERSION=24`, `GO_VERSION=1.27` and `RUST_VERSION=1.98` name a major or a
minor, so a build without a layer cache takes whatever patch release is current
that day, security fixes included, with no bump. The cost is that a publish can
carry a base move its change did not make: Node went from 24.21.0 to 24.22.0 in
the cold rebuild that added hadolint and actionlint. Before attributing a size
or behaviour change to a change, compare the base layer and the runtime versions
with the previous build. Pinning patches or digests would trade this for manual
bumps, since Dependabot cannot follow these interpolated tags (see Gotchas).

**Binary copy over installer scripts.** `COPY --from` on a pinned image tag is
reproducible and auditable; piping a remote script into a shell is neither.
argus has no distribution image, so it is fetched over HTTP instead —
but by pinned release tag, verified against the release's own `SHASUMS256.txt`,
rather than through its `curl … | sh` installer. The installer does check the
same hashes; what it does not do is pin, and its "newest release" scan does not
filter pre-releases, so an unpinned build could quietly ship an RC. The script
itself is also served from a mutable branch. The set of binaries a release ships
is not stable either — 0.3.6 dropped `argus-bg` — so a bump means checking the
release's asset list, not just the tag: a stale name 404s the build. Adding a
second first-party tool should follow the same shape.

gitleaks takes the same shape for a different reason. It does publish a
container image, but its release tarball is the artifact `ci.yml` downloads and
pins by SHA-256, so baking that same artifact keeps a version bump to one
checksum list. Its asset names say `x64` where Docker says `amd64`, so the build
maps `TARGETARCH` explicitly; an architecture without a mapping fails the build.

hadolint and actionlint take the same shape, and their case statements fail the
same way. hadolint's layout has moved twice: `Linux` became `linux` in 2.13,
and 2.15 replaced the per-asset `.sha256` files with one `checksums.sha256`,
whose names carry sha256sum's binary-mode `*`. A bump therefore means checking
the release's asset list, as with argus. actionlint's asset names already use
Docker's `amd64` and `arm64`.

kubectl takes the same shape from dl.k8s.io, Kubernetes' release host. Each
binary there has a `.sha256` beside it that holds the bare digest with no file
name, so the build writes the `sha256sum -c` line itself; an empty digest makes
a malformed line, which fails the build. Its paths already use Docker's `amd64`
and `arm64`. The pkgs.k8s.io apt repository would add a signing key and a
second package source for one binary, so the image uses neither.

helm, helm-diff and helmfile take the same shape. helm comes from get.helm.sh,
whose `.sha256sum` beside each tarball is already in sha256sum's format;
helm-diff and helmfile come from their GitHub releases, each with a checksum
list. All three name their assets with Docker's `amd64` and `arm64`. helm-diff
is a plugin, and its release tarball is the plugin as helm loads it, so the
build unpacks it into `HELM_PLUGINS` rather than running `helm plugin install`.
Installing from the repository runs the plugin's install hook, which downloads
the binary from `releases/latest` with no checksum, so it neither pins nor
verifies.

The Antigravity CLI takes the same shape for argus's reason. It has no npm
package; Google's `install.sh` asks an update service
(`https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_<arch>.json`)
for the newest release's URL and SHA-512, so it cannot pin. The tarballs live
in a public bucket under `antigravity-cli/<version>-<build>/`, where the build
number differs per release, and nothing sits beside them: the manifest is the
only published digest, and only for the newest release. The Dockerfile
therefore pins `ANTIGRAVITY_VERSION`, `ANTIGRAVITY_BUILD` and one SHA-512 per
architecture, as it does cargo-audit's SHA-256s. A bump reads both manifests
(`linux_amd64`, `linux_arm64`), which give all four values; the bucket's
`x-goog-hash` MD5 on a `HEAD` of each tarball is a cross-check from a second
source. Assets are named `linux-x64/cli_linux_x64.tar.gz` and
`linux-arm/cli_linux_arm64.tar.gz`, so the build maps `TARGETARCH` explicitly.
Each tarball holds one file, `antigravity`, which the build installs as `agy`,
the name the docs and installer use. The bucket does not list its contents;
nixpkgs' `numtide/llm-agents.nix` pins earlier builds, if one is needed for a
test.

git-lfs takes the same shape because Debian bookworm's `git-lfs` apt package
(3.3.0, built on Go 1.19) carries four unfixed High CVEs (`CVE-2026-105803`,
`CVE-2026-105802`, `CVE-2026-69261`, `CVE-2026-69260`), all fixed in upstream
3.8.1. The build fetches `git-lfs-linux-<amd64|arm64>-v<version>.tar.gz` from
GitHub Releases and checks it against `GIT_LFS_SHA256_AMD64` or `_ARM64` pinned
in the Dockerfile from the release's PGP-signed `sha256sums.asc` (verify the
signature on every bump against the keys in `git-lfs/git-lfs`'s `core-gpg-keys`
branch, cross-checked on a keyserver). Only `git-lfs-<version>/git-lfs` is
extracted into `/usr/local/bin/git-lfs`, skipping the tarball's bundled docs
and its `install.sh` (which runs `git lfs install` without `--system` and would
write `/root/.gitconfig`); the build then runs `git lfs install --system
--skip-repo` so `/etc/gitconfig` keeps the global `filter.lfs.*` entries.

**The image is the global layer: runtimes and launchers. Projects hold the
rest.** The image pins what a project calls directly — node, uv, pnpm,
pre-commit, git-lfs, gitleaks, hadolint and actionlint in every variant, plus
Go, cargo, cargo-audit, kubectl, helm and helmfile in `full` and `full-argus`. A project
holds everything those launchers run, with its configuration and locks: Python
tools as dev dependencies in `uv.lock`, run with `uv run`; frontend tools as
devDependencies in its lockfile; Go tools as `tool` lines in `go.mod`, run with
`go tool`; commit hooks pinned by `rev` in `.pre-commit-config.yaml`. A tool
earns a place in the image by being a launcher, or by sitting outside every
manifest.

gitleaks is a Go binary that commit hooks call from `PATH` — husky hooks run it
directly, and pre-commit's `gitleaks-system` hook expects it — and without one,
pre-commit's stock `gitleaks` hook downloads a Go toolchain from go.dev and
compiles gitleaks into every fresh hook cache.

hadolint and actionlint sit outside every manifest. hadolint is a Haskell
binary that no package manager here can hold, and actionlint, though a Go
tool, would need a `go.mod` that a repository of Dockerfiles and workflows does
not have and should not gain just to pin a linter. actionlint shellchecks every
`run:` block with the `shellcheck` it finds on `PATH`, the apt layer's.

kubectl sits outside every manifest too. The version it has to match is a
cluster's, not a project's, and a repository of Kubernetes manifests has no
lockfile that could hold it. It is the one pin here that follows something
outside the image; see the gotcha on it below.

helm and helmfile are launchers: helm renders and diffs a project's charts, and
helmfile runs helm for a project's `helmfile.yaml`. Neither a chart nor a
helmfile has a lockfile that could pin either one. helm-diff is a helm plugin,
and helm keeps no manifest of its plugins at all.

pre-commit is the launcher for a project's hooks, so projects take it from the
image rather than pin it, Python projects included. The project pins the hooks
and states the oldest pre-commit it accepts with `minimum_pre_commit_version`.
A repository with no Python code gains no `pyproject.toml` just to pin it. Never
run it through `uvx`: `pre-commit install` records the interpreter it ran under
in the git hook, and a uvx environment lives in uv's cache — after a `uv cache
prune` the hook finds neither that interpreter nor a `pre-commit` on `PATH`, and
every commit fails. The baked copy in `/opt/uv/tools` gives the hook a stable
interpreter.

cargo-audit completes the dependency audits for the Rust variants: the only
alternative, `cargo install cargo-audit`, compiles for minutes and lands in
`~/.cargo`. The other audit tools are deliberately not baked, because a project
can hold them. `npm audit` and `pnpm audit` ship with npm and pnpm; pip-audit is
a dev dependency, and its environment (46 MB, pip included) is not worth
carrying in every image; govulncheck is a `tool` line in `go.mod`, which
`go.sum` and the Go checksum database verify.

**Four variants, and `base` is the one that publishes as `latest`.** The ladder
is `slim` (no media or build-tool apt groups) → `base` → `full` (base plus the
headless-browser libraries, the Go and Rust toolchains, kubectl, helm,
helm-diff and helmfile — the languages dominate its size) → `full-argus`
(`full` plus first-party tooling). argus is the one component only argus
deployments want, so it rides on its own tag rather than making every `full`
consumer carry it; `full` therefore means "every general-purpose toolchain",
and `full-argus` is the only image with `argus-sidecar`. The CI matrix name for
the default variant is `base`, not `full`, because `full` is a published tag
meaning something else. Only the tag names are a public contract; the matrix
names are internal and appear in cache scopes and digest artifact names.

**Optional `COPY --from` needs a conditional stage, not a conditional `RUN`.**
The apt groups are optional because a shell `if` can wrap `apt-get`. `COPY` has
no such escape: it cannot be made conditional, and copying the Go and Rust
toolchains unconditionally would cost their full size in the layer even when
disabled. The Dockerfile therefore selects the *stage*:

```dockerfile
FROM golang:${GO_VERSION}-${DEBIAN_SUITE} AS go-true
FROM toolchain-absent AS go-false
FROM go-${INSTALL_GO} AS go-src
```

BuildKit only builds stages the target actually references, so `INSTALL_GO=false`
never pulls the golang image at all. `toolchain-absent` supplies empty
directories at the same paths so the `COPY` always has a source; it derives from
the node base, which is pulled anyway, so the disabled arm is free. The flags
must be literally `true` or `false` — anything else fails the build with an
unresolvable stage name, which is deliberate.

**Interpreters live in `/opt/uv`; uv tools live in `$HOME`.** The split is
deliberate and the two halves answer opposite questions. Interpreters are large,
shared, and part of the toolchain the image promises — a PVC mounted at
`/home/climage` must not hide them, so `UV_PYTHON_INSTALL_DIR=/opt/uv/python`.
Tools are the opposite: an agent installs them at runtime and expects them to
still be there after a pod restart, which only happens if they land on that same
volume — so `UV_TOOL_DIR`/`UV_TOOL_BIN_DIR` point into `/home/climage/.uv`.
`/opt/uv` stays `chown`ed to the runtime user and `/opt/uv/bin` stays on `PATH`,
so a derived image that wants tools in a layer instead of on a volume overrides
the two vars and needs no `PATH` change. The image does exactly that for its own
pre-commit, setting the two vars for that one `RUN` only.

Go and Rust follow the same rule, and it is the rule to apply to any language
added later. Toolchain outside `$HOME` (`/usr/local/go`, `/opt/rust`), runtime
installs under it (`GOBIN=~/.go/bin`, `CARGO_INSTALL_ROOT=~/.cargo`), with the
`$HOME` directories ahead on `PATH`. The smoke test asserts the second half for
each language, because losing it is invisible until a pod restarts.

**All Go state is consolidated under `~/.go`.** Go's defaults spread it across
three places — `~/go` for `GOPATH`, `~/.cache/go-build` for the build cache and
`~/.config/go` for the env file. Since the deployment mounts a volume at
`/home/climage`, and the module and build caches are the two things that grow
without bound, they are worth having in one prunable directory rather than
three: `GOPATH`, `GOBIN`, `GOCACHE` and `GOENV` are all set explicitly, and
`GOMODCACHE` follows `GOPATH` for free. The deliberate trade-off is the break
from the near-universal `~/go` convention, so code that hardcodes `$HOME/go`
rather than reading `go env GOPATH` will not find anything.

**Runtime-writable global npm and pnpm prefixes.** `NPM_CONFIG_PREFIX=/home/climage/.npm-global`
is on `PATH` ahead of `/usr/local/bin`, so an agent can `npm install -g` more
tooling without root. Same reasoning as uv tools: in `$HOME`, therefore on the
volume, therefore still installed after a restart. pnpm follows the identical
split: the pinned `pnpm` itself is installed as root into `/usr/local` with the
agent CLIs, while `PNPM_HOME=/home/climage/.local/share/pnpm` — pnpm's own
default location, and where its content-addressed store already lives — takes
`pnpm add -g` installs, with `$PNPM_HOME/bin` on `PATH`.

corepack ships inside the Node.js distribution, so its version follows the base
image rather than a pin here (0.37.0 with Node 24.24.0 in 0.7.4). It is
deliberately not enabled: `corepack enable` writes its shims next to the
`corepack` binary, into root-owned `/usr/local/bin`, where the runtime user
cannot write and where its `pnpm` shim would take the path the pinned `pnpm`
already occupies. `corepack pnpm` needs no shims. For pnpm 11 and
later corepack runs the package's `bin/pnpm.mjs`, which downloads pnpm's native
binary on first use into `~/.cache/node/corepack`.

**Yarn is removed, not merely absent.** The official node image for Node 24
installs Yarn Classic 1.22.22 into `/opt/yarn-v1.22.22`, with `yarn` and
`yarnpkg` linked into `/usr/local/bin`. The build deletes all three because a
stray `yarn` in a pnpm project writes a second lockfile, and points projects
that need Yarn to `corepack yarn`. Deleting in a later layer saves no space,
since the files remain in the base layer, and the base's `ENV
YARN_VERSION=1.22.22` cannot be unset, so it lingers. The node images for
Node 26 no longer install yarn; after that bump the `rm` is a no-op that can
go, while the smoke test's yarn-absent check stays.

**`tini` as PID 1.** Agent sessions spawn long chains of subprocesses. Without an
init, orphaned children accumulate as zombies and signals do not propagate.

**The default command dispatches on stdin, and the keep-alive lives in the
image.** `CMD` is `climage-idle`, not `bash`. An environment image has no single
correct default: a terminal wants a shell, a pipe wants a script interpreter, and
an orchestrator wants a process that stays up. `bash` only satisfies the first
two — headless it reads EOF and exits 0, which Kubernetes reports as
`CrashLoopBackOff`. The alternative was pushing `command: ["sleep", "infinity"]`
into every deployment manifest, which spreads a property of the image across
every consumer and (for Helm charts built on a shared library) demands a command
override the library may not expose. `sleep` is `exec`'d, so it keeps the PID
`tini` signals and shutdown stays immediate.

**Optional groups are recorded, not guessed.** `INSTALL_MEDIA` and
`INSTALL_BUILD_TOOLS` (like the agent-CLI flags) are written to
`/etc/climage-build.env` at build time. `tests/smoke.sh` sources that file and
promotes each group to *required* when it was enabled — so a slim build passes
while a default build that silently lost ffmpeg still fails. Marking those tools
merely "optional" in the test would have hidden exactly the regression the test
exists to catch. The same file records `GIT_LFS_VERSION`, `HADOLINT_VERSION`,
`ACTIONLINT_VERSION`, `KUBECTL_VERSION`, `HELM_VERSION`, `HELM_DIFF_VERSION`,
`HELMFILE_VERSION` and `ANTIGRAVITY_VERSION`, and the smoke test fails when a
binary reports another version. git-lfs is also held to a `>= 3.8.1` floor and
checked for its four `filter.lfs.*` entries in `/etc/gitconfig`; kubectl's pin
is checked only in the variants whose `INSTALL_KUBECTL` put the binary there,
the three Helm pins only where `INSTALL_HELM` did, and agy's only where
`INSTALL_ANTIGRAVITY` did.

**Smoke test as the contract.** The image's promise is "these commands exist and
work". `tests/smoke.sh` encodes exactly that, and CI blocks a push if it breaks.

## Conventions

- **Adding a tool** touches three places: the `Dockerfile` package list, the
  `REQUIRED` array in `tests/smoke.sh`, and the tool table in `README.md`. A
  change that misses the smoke test is not covered by CI.
- **User-facing configuration lives in `CONFIGURATION.md`**, not the README: a
  new or changed build arg or runtime `ENV` updates its table there, and a
  change to any agent CLI's update handling updates its column in the Agent
  CLI updates table, keeping every column's rows the same.
- **Optional tooling** (anything behind a build arg) goes in the `OPTIONAL`
  array in the smoke test, which reports `skip` instead of failing.
- Group apt packages by purpose and keep the grouping comment accurate.
- Conventional Commits; scope is usually `docker`, `ci`, or `docs`.
- Workflow actions are pinned to a full commit SHA with the release in a
  trailing comment (`@<sha> # v4.4.0`); Dependabot's `github-actions` updater
  bumps both. The workflow defaults to `permissions: contents: read`, so a job
  that needs more declares it, and every checkout sets
  `persist-credentials: false` because no job pushes to git.
- Shell scripts are `bash` with `set -euo pipefail` and must pass `shellcheck`.
- `.pre-commit-config.yaml` pins every hook by `rev` and sets
  `minimum_pre_commit_version` to the highest `minimum_pre_commit_version` its
  hooks declare in their own `.pre-commit-hooks.yaml` at that `rev`. A `rev`
  bump re-checks it.

## Gotchas

**Debian renames two binaries.** `fd-find` installs as `fdfind` and `bat` as
`batcat`, to avoid clashing with unrelated packages. The Dockerfile symlinks both
into `/usr/local/bin`. Remove the symlinks and the smoke test fails, not the
build.

**`ARG` scope resets at every `FROM`.** Args declared before the first `FROM` are
global but are only visible inside a stage if re-declared there. The
`PYTHON_VERSION` / `INSTALL_CLAUDE_CODE` args are declared after the final
`FROM` for this reason.

**Dependabot does not follow `FROM image:${ARG}`.** The docker ecosystem updater
handles literal tags in `FROM`; it does not reliably rewrite an `ARG` default
consumed by an interpolated `FROM`. Treat the `UV_VERSION` and `RUFF_VERSION`
defaults as manually maintained — check Astral's releases when touching the
Python toolchain. The `node` base tag is likewise interpolated.

**The `Makefile` must not keep its own copy of the version pins.** It used to
default `UV_VERSION`/`RUFF_VERSION` itself and pass them as `--build-arg`
unconditionally, which quietly drifted two releases behind the `Dockerfile` —
`make build` and `make test` then validated an image CI never publishes. The
pins now live only in the `Dockerfile`; the `Makefile` forwards a build arg only
when one is set. Do not reintroduce a default there, for any arg.

**Make inherits the environment, and the base image exports `NODE_VERSION`.**
The official `node` image sets `ENV NODE_VERSION` to its full release
(`24.24.0` in 0.7.4), so running `make` *inside* a climage
container hands that value to the build and pins it to the host container's
Node patch release instead of the intended major. `?=` is not a
defence — it only assigns when a variable is undefined, and an environment
variable is defined. The `build_arg` function therefore tests `$(origin …)` and
accepts only `command line` and `file` (the latter being `.env`, which is
`-include`d). Any new build arg wired into the `Makefile` needs the same
treatment; a bare `make -n build` inside the image is how to check it.

**ghcr's manifest API is slow.** `docker manifest inspect ghcr.io/astral-sh/...`
routinely takes 10-15s, so probing candidate tags under a short timeout reports
existing tags as missing and silently pins you to a stale version. Allow at
least 60s per probe, or read the version from PyPI (`pypi.org/pypi/ruff/json`),
which tracks the same releases and answers immediately.

**uv is on Docker Hub, ruff is not.** `astral/uv` is an official image, but the
only ruff images on Docker Hub are third-party rebuilds. Both stages therefore
pull from ghcr, deliberately — do not "fix" the inconsistency by pointing ruff
at an unofficial namespace.

**`.dockerignore` excludes everything by default.** It is an allowlist (`*` then
`!scripts`). A new file that must be `COPY`ed into the image needs an explicit
un-ignore line, or the build fails with "file not found".

**`/etc/profile` overwrites `PATH`.** Debian sets `PATH` from scratch for login
shells, so `bash -lc '...'` — a very common way for agents to run commands —
would lose `~/.uv/bin`, `/opt/uv/bin` and the npm global prefix that the
`ENV PATH` line adds. `/etc/profile.d/10-climage-path.sh` puts them back. The
smoke test asserts this; do not delete the drop-in as redundant with `ENV PATH`.
The drop-in interpolates `UV_TOOL_BIN_DIR` at build time rather than hardcoding
it, so moving the tool dir stays a one-line change.

**`uv tool` bin dir must be user-writable.** Pointing `UV_TOOL_BIN_DIR` at
`/usr/local/bin` looks tidy but breaks `uv tool install` for the unprivileged
user with `Permission denied`. It lives at `/home/climage/.uv/bin`, created and
chowned in the build, and on `PATH`.

**`python3` is a symlink, not Debian's interpreter.** `/usr/local/bin/python3`
points into `/opt/uv/python/...` and wins over `/usr/bin/python3` on `PATH`.
System scripts keep working because their shebangs name `/usr/bin/python3`
explicitly. This is done with plain symlinks rather than `uv python install
--default`, which is still flagged experimental upstream.

**Both agent CLIs track npm `latest`, by choice.** `@anthropic-ai/claude-code`
publishes `stable`, `latest`, and `next`, where `latest` equals `next` and runs
ahead of `stable` — often by several weeks (2.1.311 vs 2.1.327 at the time of
writing). `@openai/codex` publishes no `stable` tag at all; its non-`latest`
tags are alpha/beta and platform-specific builds. Rather than have the two CLIs
follow different release trains, both pins follow `latest`. The trade-off is
deliberate: newer features, less soak time. Check `npm view <pkg> dist-tags`
before bumping, and if a Claude Code release ever regresses, `stable` is the
fallback channel to pin to. The Antigravity CLI is not on npm and has one
channel, the release its update service's manifest names; its pin follows that.

**`npx skills` runs the pin because the image replaces `npx`.** npm's npx looks
for an installed command in the current project and under npm's global prefix,
which `NPM_CONFIG_PREFIX` moves to `~/.npm-global`. The image installs `skills`
into `/usr/local`, as it does the agent CLIs, so npm's npx never finds it and
runs the registry's `latest` instead, and npm has no setting for a second place
to look. `/usr/local/bin/npx` is therefore a link to `climage-npx`, which runs
`/usr/local/bin/skills` for a bare `skills` after at most `-y`, `--yes`,
`--no-install` or `--no --`. Everything else goes to npm's own `npx-cli.js`:
other commands and options, `skills@<version>`, and a `skills` that the project
or `npm install -g` provides, so both of those still override the pin.

`npm exec skills` does not go through `npx` and still fetches `latest`. An npm
upgrade drops the wrapper without an error: `npm install -g npm` puts npm's npx
in `~/.npm-global/bin`, ahead on `PATH`, and with `--prefix /usr/local` it
replaces the link (checked with npm 11.21.3). The build fails if the base
image's `npx` is not the `npx-cli.js` the wrapper calls. To check by hand, use
`npx --no -- skills --version`: `--no` refuses to download, while a plain
version print looks right whenever the pin is also `latest`.

Two simpler links were measured and rejected. One in `~/.npm-global/bin` is
hidden by a home volume and makes `npm install -g skills` fail with `EEXIST`.
One in `/node_modules/.bin` makes `/` the npm prefix of every empty directory,
where `npm install` then fails with `EACCES`.

**Claude Code's self-update defeats the pin, so the image turns it off.** Left
alone, Claude Code updates itself with `npm install -g`, which honours
`NPM_CONFIG_PREFIX` and so installs into `~/.npm-global` — on the home volume,
and ahead of `/usr/local/bin` on `PATH`. From then on that copy shadows the
image's, and because the volume outlives the container it keeps shadowing every
later image too: a pod on v0.1.1, which ships 2.1.280, was found running 2.1.278
from the volume, and `claude doctor` reported the update that put it there.
`ENV DISABLE_AUTOUPDATER=1` makes `CLAUDE_CODE_VERSION` authoritative again,
matching how every other tool in the image is handled. Only the value `1`
disables updates — `claude doctor` reports `0` and the empty string as enabled
— so `0` is the documented opt-out, and the smoke test asserts the exact value.
`skills` has no update mechanism at all. Codex has two, and the image turns
both off by default — see the two Codex entries below. The Antigravity CLI has
one, stopped twice; see its entry after Codex's.

The variable stops only the unattended update. `claude update`, run by hand,
checks `DISABLE_UPDATES` alone (read from the 2.1.295 binary), which the image
does not set, and installs into `~/.npm-global` the same way. Nor does the
variable remove a shadow copy an earlier image already let in. On an existing
volume, `which -a claude` shows whether one is there, and
`npm uninstall -g @anthropic-ai/claude-code` (as the runtime user, which targets
`~/.npm-global`) removes it.

**Codex's background daemon updates itself silently, so the image turns off its
auto-start.** Since 0.157 (`daemon_auto_start`, now stable and default `true`,
re-checked unchanged at 0.179.0), every interactive `codex` launch starts an
app-server daemon. The first start
copies the running CLI package into `~/.codex/packages/app-server-daemon/` —
424 MB on the home volume — with no prompt, and a companion `daemon-updater`
process then replaces that copy from `install.sh`: first after five minutes,
then hourly. Measured in a throwaway `CODEX_HOME`, a daemon seeded from npm
0.159.1 was running 0.159.2 330 seconds later, with `codex app-server daemon
version` reporting `cliVersion 0.159.1` against `appServerVersion 0.159.2`.
Interactive sessions talk to that daemon, so they run whatever it last fetched
while `codex --version` still reports the pin. Do not trust the source here
without re-running that experiment: the updater's eligibility check
(`is_stable_standalone_release`) reads as if a package copied from npm would be
skipped, but the copy is written with the same `auto-update-version` marker an
`install.sh` install gets, so it qualifies.

The image writes `[features] daemon_auto_start = false` to
`/etc/codex/config.toml` — Codex's system layer, below the user's
`~/.codex/config.toml`, so it is a default a user can still override, and
outside `$HOME`, so a home volume cannot hide it. Interactive `codex` then runs
its server in-process, as it did before 0.157. The smoke test asks `codex
features list` for the effective value rather than grepping the file, so a
release that stops reading the system layer fails CI. The flag has nearly gone
once: during 0.168.0 Codex retired it, ignoring the configured value and leaving
`--no-daemon` per launch as the only opt-out, then restored it before the
release (openai/codex#58940, #59447). The smoke check fails on anything but
`false`, so a retirement fails CI whether the flag drops out of the list or
reverts to `true`. Explicit `codex agents`,
`codex app-server daemon start` and `codex remote-control` still start the
daemon, updater included; its own `auto_update_enabled` lives in
`~/.codex/app-server-daemon/settings.json`, beyond the image's reach. `codex exec`
and `codex app-server --stdio`, which is how argus drives Codex, never involve
it. A volume that already ran a daemon keeps its copy in
`~/.codex/packages/app-server-daemon/`. `codex app-server daemon stop` stops the
server but, in testing, left the `daemon-updater` running; kill it by the PID in
`~/.codex/app-server-daemon/daemon-updater.pid` before removing the directory.

**pnpm 11 moved its global bin directory, and refuses to install without it.**
pnpm 10 linked global bins straight into `$PNPM_HOME`; 11 and 12 use
`$PNPM_HOME/bin` (checked with `pnpm bin -g` on 10.34.6, 11.28.5, 12.10.1,
12.23.0, 12.28.0 and 12.30.1), and `pnpm add -g` fails with
`ERR_PNPM_GLOBAL_BIN_DIR_NOT_IN_PATH` unless that exact directory is on `PATH`
— a `PATH` entry for `$PNPM_HOME`, the long-standing `pnpm setup` convention, is
not enough. The smoke test therefore asks pnpm (`pnpm bin -g`) rather than
trusting the `PATH` entry, so the next layout move fails CI instead of every
agent's first global install. A missing `PNPM_HOME` is not a problem: under a
home volume the build-time directory is hidden, and `pnpm add -g` recreates it.

Two pnpm behaviours resemble the CLI self-updates above but are deliberately
left alone. A project's `packageManager` field (`"pnpm@10.34.6"`) makes pnpm
download and run that version for the project — measured at 12.10.1: `pnpm
--version` inside such a project printed 10.34.6, outside it 12.10.1. That is per-project
and wanted, the same trade as Go's `GOTOOLCHAIN=auto`. And `pnpm self-update`
installs into `$PNPM_HOME/bin/pnpm`, which shadows the image's pin exactly as
Claude Code's updater did — but only when someone runs it; pnpm has no
automatic path. `which -a pnpm` shows a shadow copy, and
`pnpm remove -g pnpm` removes it.

**Codex's startup update prompt is off by default; a user can turn it back
on.** The interactive TUI checks for a newer release on every launch
(`check_for_update_on_startup`, default `true`) and offers *Update now* / *Not
now* / *Don't remind*, with *Update now* pre-selected. Accepting it — one Enter
— executes `npm install -g @openai/codex`, which lands in `~/.npm-global` and
shadows the image exactly as Claude Code's self-update did. The image therefore
writes `check_for_update_on_startup = false` into the same
`/etc/codex/config.toml`, as a top-level key above `[features]`: below the
header, TOML would read it as `features.check_for_update_on_startup`. A user
turns the prompt back on with `check_for_update_on_startup = true` at the top
of `~/.codex/config.toml`, or for one run with
`codex -c check_for_update_on_startup=true`.

The smoke test reads the effective value from `codex doctor --json`
(`.checks["updates.status"].details["check for update on startup"]`, a string).
`codex doctor` exits non-zero when any check fails, and with no login
`auth.credentials` always does in a smoke run, so the test reads the report and
ignores the exit status. `codex update`, run by hand, ignores the key — with the
key off and a stub `npm` on `PATH`, 0.162.0 still ran
`npm install -g @openai/codex` — so it can shadow the pin, as a manual
`claude update` can.

**The Antigravity CLI's self-updater is stopped twice, and `agy update` only by
the second stop.** On a launch, at most once every 15 minutes, agy checks
Google's update service and installs into the directory the binary runs from.
`AGY_CLI_DISABLE_AUTO_UPDATE=true` ends the check as it starts
(`auto_updater.go:262` in 1.6.2, logged as `Auto-update disabled via
environment variable AGY_CLI_DISABLE_AUTO_UPDATE`). Up to 1.5.29 only the
literal `true` counted. Since 1.6.2 `1` and `on` count too, in any case and
with spaces around them trimmed, while `yes`, `t` and `y` still go on to the
second stop. That stop is the
install directory: a later check finds `/usr/local/bin` unwritable for the
runtime user and logs `Directory /usr/local/bin is not fully accessible
(readable: true, writable: false), skipping update` (`auto_updater.go:289`). A
manual `agy update` ignores the variable but fails on the same check, and
writes nothing into `$HOME`: no `~/.local/bin/agy`, the installer's default.
So unlike Claude Code and Codex, a manual update cannot shadow the pin. All of
this was measured as uid 1000 against a root-owned 1.5.14, which had a newer
release to find, and the variable's two branches re-checked on 1.5.15, 1.5.29
and 1.6.2. The variable stays although the directory alone blocks the install:
it is upstream's documented switch, and it still holds in a derived image that
makes `/usr/local/bin` writable. Each launch writes the decision to
`~/.gemini/antigravity-cli/log/cli-<timestamp>.log`, and the smoke test reads it
from `agy --log-file <file> agents`, which needs no login and no network.
Upstream documents `true`, and its 1.6.2 changelog adds `1` and `on`; with an
older agy, the `1` some third-party guides give leaves the check on.

**The Antigravity CLI's amd64 build refuses CPUs without PCLMULQDQ.** It is
built with Google's `go/sigill-fail-fast` check, and before anything else it
compares the CPU against the features it was compiled for: cmpxchg16b, popcnt,
SSE through SSE4.2, SSSE3 and PCLMUL. On a CPU missing one it exits at once
with `FATAL ERROR: This binary was compiled with pclmul enabled, but this
feature is not available on this processor`. Every x86 server CPU from the last
decade has them, and so do GitHub's runners, but a KVM guest given QEMU's
generic CPU model (`QEMU Virtual CPU version 2.5+`) does not, and there
`agy --version` and the smoke test's agy checks fail while CI passes. Give the
VM the host CPU model (`-cpu host`) instead. To inspect agy on such a machine
anyway, Debian's `qemu-user` runs it as a single process:
`qemu-x86_64 -cpu max /usr/local/bin/agy`. A child process agy spawns runs
natively again and dies the same way.

**`SHELL` is set with `ENV`, and checking it from bash lies.** Docker sets no
`SHELL` of its own, and the `SHELL` Dockerfile directive only governs `RUN`
steps. Agents and tools read `$SHELL` to pick the shell they spawn, and without
it fall back to `/bin/sh` — dash on Debian, which rejects `[[ ]]`, arrays and
`pipefail`. It lives in `ENV` rather than `entrypoint.sh` because `docker exec`,
which orchestrators use against a running container, bypasses the entrypoint.
Verifying it is its own trap: bash assigns `SHELL` from the passwd entry when
it is unset but does not export it, so `echo $SHELL` in a bash session prints
`/bin/bash` while every child process still sees nothing. Check with
`printenv SHELL`, a separate process, as the smoke test does.

**The runtime user is renamed, not created; its group is shared, not per-user.**
`usermod` renames the base image's `node` account to `climage` in place, so it
keeps uid 1000 — the value that makes bind-mounted host files land with usable
ownership for a typical single-user Linux host. Adding a second account would
have left uid 1000 occupied by `node` and pushed `climage` to 1001. Everything
after that step refers to `${USERNAME}`; a hardcoded `node` or `/home/node` is a
bug. Note that anything deriving from this image with `--user node` or a
`/home/node` path breaks — the smoke test asserts the identity so the contract
is explicit.

The primary group is Debian's stock `users` (gid 100), set with `usermod -g`;
there is no `climage` group, and the emptied `node` group is deleted. A shared
gid is what makes an arbitrary-uid run (`--user 5000:100`, as orchestrators that
allocate uids do) land in a group that still reaches group-readable paths, where
a per-user gid 1000 would have left it in a group of one. Deleting `node` also
frees gid 1000, so a host group of that gid no longer silently matches a
container group through a bind mount.

Two consequences. Every `chown` in the build must use `${USERGROUP}`, not
`${USERNAME}:${USERNAME}` — miss one and files keep a gid that no longer exists
in the image (`/opt/uv` alone is ~5.4k files); the smoke test greps for exactly
that. And files the container creates in a bind mount now arrive group-owned by
gid 100, so host tooling that relies on the *group* of written files — a shared
group-writable checkout, a CI runner checking group bits — sees `users` instead
of the host user's own group. Ownership by uid is unchanged, which is what the
common single-user case actually depends on.

Group *write* access is a separate question and deliberately not granted: `$HOME`
and `/workspace` stay `0755`, so an arbitrary uid can read them but not write.
Making the image writable for uid-allocating orchestrators means `0775` plus
setgid on those directories — a larger change that widens write access for every
deployment, so it is left to whoever needs it.

**Agent state spans several top-level `$HOME` entries.** Claude Code uses
`~/.claude/` plus a sibling `~/.claude.json`; Codex uses `~/.codex/`; the
Antigravity CLI uses `~/.gemini/` (`antigravity-cli/` for settings, logs,
conversations and updater state, `config/` for MCP servers and hooks); the
`skills` CLI adds `~/.agents/` (the canonical skill copies) and symlinks from
there into each agent's directory. Anything persisting agent state needs the
whole home, not one subdirectory — and because skills are symlinks into
`~/.agents`, persisting `~/.claude` alone yields dangling links.

Google documents the Antigravity CLI's login tokens as kept in the OS keyring,
which on Linux means secret-service over D-Bus, and a container runs neither.
Where agy keeps a login here has not been checked; confirm one survives a
container restart before relying on the home volume for it. Without a browser,
agy prints a sign-in URL and accepts the authorization code pasted back.

**A volume over `$HOME` hides the build-time home, and `climage-idle` changes
what a detached container does.** Two consequences of the deployment story worth
knowing before changing either. First, mounting a PVC at `/home/climage` shadows
`~/.npm-global`, `~/.uv` and `~/.cache` as created in the build; npm and uv
recreate them on demand, and the toolchain itself is unaffected because the
interpreters live in `/opt/uv` — keep *those* out of `$HOME`. The corollary is
that anything the build installs through `npm install -g` or `uv tool install`
is invisible at runtime under a home volume, which is why the agent CLIs are
installed as root into `/usr/local` (the base image's npm prefix at that point)
and not through the runtime prefix. Second, `docker run --rm kr4t0n/climage`
with no arguments and no terminal used to exit immediately (bash on EOF) and now
blocks forever; scripts relying on that exit must pass an explicit command. The
smoke test pins both branches of the dispatch (parks on `/dev/null`, runs a piped
script), so a regression fails CI rather than a deployment.

**Size levers, measured.** `docker image inspect --format '{{.Size}}'` — what
the CI size step runs — reports the *uncompressed* on-disk total. This file
previously claimed the opposite, that it reported the compressed size and the
real figure was three times larger; that was wrong, and dividing by three to
"correct" it understates the image badly. The compressed number in the README's
variants table is the registry figure, and it comes from Docker Hub, not from
`inspect`. The check that settles it: CI reports 1.9 GB for the base build,
against a README that lists 2.0 GB uncompressed and 698 MB compressed.

That holds only on the arm64 runners now (Ubuntu 24.04, Docker 28, overlay2).
`ubuntu-latest`, the amd64 runner, moved to Ubuntu 26.04 with Docker 29.4.2 and
the containerd image store, and there the same command prints a figure that
matches the compressed registry size instead: 996M for `base` at 0.7.4, against
995.90 MiB on Docker Hub. Until the size step changes, take amd64 uncompressed
figures from the registry: sum the file sizes in each layer's `tar tv` listing.

At 0.7.4 the four variants are 1.9 GB (`slim`), 2.5 GB (`base`), and 3.7 GB
for both `full` and `full-argus` on amd64, all four computed from the
registry; arm64 runs up to 0.2 GB smaller outside `slim` (1.9, 2.5, 3.5 and
3.5 GB from the registry, where CI rounds up to 2.0G, 2.5G, 3.6G and 3.6G;
`slim` is 9 MB larger on arm64 because its apt, agent-CLI and Debian base
layers run larger).
The README gives GiB rounded to the nearest 0.1, not up as `numfmt` rounds:
`full` holds 3,967,656,502 B of files (3.695 GiB) and `full-argus`
3,979,518,740 B (3.706 GiB), 3.7 GB each in the README, which `numfmt` would
print as 3.7G and 3.8G for 12 MB of difference.

The CI figure is rounded *up* — `numfmt --to=iec` rounds away from zero, so
2,147,483,649 bytes prints as `2.1G` — which makes step changes look up to
0.1 GB larger than they are. The pnpm release moved `base` from `1.9G` to
`2.1G` on roughly 85 MB of real growth. Attribute a step change from the
registry instead: diff the per-layer compressed sizes of the old and new
manifests (amd64), which are exact. For that release the diff was +36.3 MB,
all in three layers: pnpm +25.0, agent CLIs +9.5, the apt layer +1.8.

Refreshing the compressed column has its own trap: Docker Hub's tag API reports
`full_size` for one architecture only — arm64, the smaller — so read
`.images[]` and pick `amd64` explicitly, or the table understates the image by
tens of megabytes. The breakdown was read from 0.7.4's layers, except for pnpm,
helm-diff and helmfile, which are newer here than in 0.7.4 and were sized from
their release artifacts. The Go and Rust toolchains account for most of the
~1.2 GB between `base` and `full` (the browser libraries are ~4 MB of it,
kubectl 59 MB, and helm, helm-diff and helmfile 291 MB), of which Go's
`/usr/local/go` is 245 MB (Go 1.27.5), leaving Rust the larger half.
`full-argus` adds only the argus-sidecar binary on top — 12 MB uncompressed, 5
MB in the registry — separating the two in the README's uncompressed column
only when they straddle a 0.1 GiB rounding boundary (they did at 0.7.3, not at
0.7.4). Then agent CLIs ~760 MB of native binaries (Claude Code 326 MB and
Codex 433 MB as of 2.1.355 / 0.179.0) and agy's 375 MB (1.6.2; 353 MB on arm64,
128 MB compressed), ffmpeg's dependency tree 406 MB, the build-essential chain
239 MB, the base image ~230 MB, uv's CPython 115 MB (3.12.14), and pnpm's 70 MB
(as of 12.30.1) — pnpm 12 ships a self-contained native executable rather than
JavaScript, so its npm-registry size (5 MB) badly understates what lands on
disk. git-lfs adds a 14 MB static binary (13 MB on arm64; 5 MB compressed) to
every variant, gitleaks 22 MB, hadolint 56 MB (60 MB on arm64; 12 MB
compressed), actionlint 6 MB, and pre-commit's tool environment 17 MB;
cargo-audit adds 15 MB (13 MB on arm64) to the two Rust variants. kubectl adds
59 MB (55 MB on arm64; 17 MB compressed) to both `full` variants, helm 62 MB
(58 MB; 18 MB), helm-diff 84 MB (78 MB; 34 MB; 3.15.16), which ships
unstripped, and helmfile 146 MB (135 MB; 42 MB; 1.9.0), whose module requires
both the Helm 3 and the Helm 4 libraries. Only the group flags move the needle;
trimming individual utilities does not. `python3-dev`/`python3-venv` were
dropped as redundant — `python3` resolves to uv's interpreter, so C extensions
build against uv's headers, not Debian's 3.11 ones.

**dpkg exclusions only affect later installs.** `/etc/dpkg/dpkg.cfg.d/01-climage-nodoc`
drops docs and manpages, so it must be written before the first `apt-get
install`; files already in the base image are unaffected. Copyright files are
explicitly re-included for licence compliance. Likewise `/usr/share/i18n` is
removed only *after* `locale-gen`, which compiles what it needs into
`/usr/lib/locale`.

**The image ships no apt package index.** Every apt layer ends with
`rm -rf /var/lib/apt/lists/*`, so a fresh container has nothing to resolve
against and `apt-get install <anything>` fails with `E: Unable to locate
package` — which reads exactly like the package not existing in Debian. Any
runtime install needs `apt-get update` first (and root, via `docker exec -u 0`).
This has already cost one debugging session, chasing package names that were
present all along.

**Browser support is libraries only, never a browser binary.** `INSTALL_BROWSER`
installs the ATK/AT-SPI stack, X11 extensions and fonts that Chromium links
unconditionally — headless included. It deliberately does not bake in a
Playwright or Puppeteer browser build: those are version-coupled to the client
library, so a bundled copy is re-downloaded by any project on a different
version while still costing image size. The libraries are the part that needs
root and the part that is version-agnostic, so that is the part the image owns.

**The browser group is nearly free, but only inside the media group.** It adds
~4 MB (3.7 MB of files in 0.7.4's amd64 apt layer) because ffmpeg already
pulls mesa, libdrm, libgbm and libasound, and
ImageMagick pulls cairo, pango and glib. On a `slim` build (`INSTALL_MEDIA=false`)
the same group would drag that whole chain in — do not assume the cost carries
over between variants.

**Three browser library names change on Debian 13.** `libatk1.0-0`,
`libatk-bridge2.0-0` and `libatspi2.0-0` become `…t64` under the 64-bit `time_t`
transition; `libxcomposite1` and `libxdamage1` keep their names. Bumping
`DEBIAN_SUITE` to trixie breaks this group until those three are renamed.

**Rust cannot link without `INSTALL_BUILD_TOOLS`.** `rustc` shells out to `cc`
for the link step, so `INSTALL_RUST=true INSTALL_BUILD_TOOLS=false` yields a
Rust that compiles nothing while `rustc --version` still answers happily. Same
shape as the browser/media coupling. The smoke test compiles and runs a
hello-world rather than trusting the version string, which is the only way this
failure becomes legible instead of an opaque error inside someone's `cargo
build`. Go has no such dependency until a project enables cgo.

**`cargo` is a rustup shim, so `CARGO_HOME` must stay out of `$HOME`.** The
instinct is to put `CARGO_HOME` on the home volume next to `~/.uv` and
`~/.npm-global`, but `rustc`, `cargo` and `rustfmt` are rustup proxy binaries
living in `$CARGO_HOME/bin` — a volume mounted at `/home/climage` would hide the
commands themselves, not just the cache. `CARGO_HOME` and `RUSTUP_HOME` are
therefore in `/opt/rust`, and `CARGO_INSTALL_ROOT` (which is only where
`cargo install` writes) is the part that lives under `$HOME`. The consequence to
accept: cargo's registry cache is in `/opt/rust/cargo` and is *not* persisted by
a home volume.

**The official rust image ships neither clippy nor rustfmt.** It installs with
`--profile minimal`. Both are added with `rustup component add` after the copy,
followed by a `chown` so the runtime user can add more later. If a future bump
appears to lose them, check whether the upstream profile changed.

**cargo-audit's x86_64 glibc build does not run on bookworm.** It needs glibc
2.39 and bookworm has 2.36, so amd64 installs the static
`x86_64-unknown-linux-musl` build. There is no aarch64 musl build, and the
`aarch64-unknown-linux-gnu` one needs only glibc 2.18. Re-check both on every
bump with `strings cargo-audit | grep -oE 'GLIBC_[0-9.]+' | sort -V | tail -1`.
rustsec publishes no checksum list, so the Dockerfile pins each tarball's
SHA-256 itself. Compute them from the downloads and cross-check them against
the digests GitHub records for the release assets
(`gh api repos/rustsec/rustsec/releases/tags/cargo-audit/v<version>`, field
`.assets[].digest`). Nothing bumps the version or the digests automatically.
The advisory database is cloned into `$CARGO_HOME/advisory-db`, so like the
registry cache it sits in `/opt/rust/cargo` and a home volume does not persist
it; each new container fetches it again on its first audit.

**The Go module cache is read-only, and one Go directory refuses to move.**
Two quirks of `~/.go` worth knowing before debugging either. Go writes the
module cache mode `0444`/`0555`, so `rm -rf ~/.go/pkg/mod` fails with a wall of
permission errors — `go clean -modcache` is the supported way to reclaim that
space, which matters because it grows without bound on a mounted home volume.
And `GOTELEMETRYDIR` is a *non-settable* go env value derived from
`os.UserConfigDir()`, so a few KB of local-only telemetry counters stay at
`~/.config/go/telemetry` no matter what the other four variables say. Short of
overriding `XDG_CONFIG_HOME` image-wide, which would move every other program's
config too, that one cannot be consolidated. It is on the volume regardless.

**Go's `GOTOOLCHAIN` default can override the pinned version.** `GOTOOLCHAIN` is
deliberately left at its default (`auto`), so a project whose `go.mod` requires a
newer Go than `GO_VERSION` downloads that toolchain into `GOPATH` at build time
rather than failing. That is the right behaviour for an agent that builds
arbitrary repositories, but it does mean `GO_VERSION` is a floor rather than a
guarantee — unlike `PYTHON_VERSION`, which is exactly what runs. Set
`GOTOOLCHAIN=local` at runtime if a deployment needs the pin to be strict.

**Debian's `golang` and `rustc` packages are far too old to use.** bookworm ships
Go 1.19 and Rust 1.63. That is why these two toolchains come from official
images rather than the apt layer, despite apt being the pattern for every other
group. Do not "simplify" them into the package list.

**Dependabot does not track the language images either.** `FROM
golang:${GO_VERSION}-...` is interpolated, so the same limitation as
`UV_VERSION`/`RUFF_VERSION` applies: treat `GO_VERSION` and `RUST_VERSION` as
manually maintained. `https://go.dev/VERSION?m=text` and
`https://static.rust-lang.org/dist/channel-rust-stable.toml` both answer
immediately and are the quickest way to check current stable.

**kubectl follows a cluster's minor, and nothing bumps it.** kubectl supports
API servers one minor older or newer than itself, so `KUBECTL_VERSION` tracks
the cluster the `full` variants are deployed on, whose API server reports 1.35,
rather than Kubernetes' newest release. At the time of writing that was 1.37.1,
two minors ahead and outside the skew policy. Take the newest patch of the
cluster's minor from `https://dl.k8s.io/release/stable-1.<minor>.txt`
(`stable-1.35.txt` gave 1.35.11), and move the minor only when the cluster
upgrades. The build fetches the digest from beside the binary, so a bump
changes the version alone. Dependabot sees no `FROM` and no manifest for it, so
like `GO_VERSION` it is maintained by hand.

The smoke test runs `kubectl version --client` and nothing else: without
`--client`, kubectl looks for a server, and nothing in the build or in CI may
contact a cluster. kubectl's own state, `~/.kube/config` and the discovery
cache in `~/.kube/cache`, sits under `$HOME`, so a home volume keeps it.

**Helm stays on 3.x, because helm-diff's default changes under Helm 4.**
`helm diff upgrade` with no `--dry-run` flag renders the chart through
`helm template`. Under Helm 3 it passes `--dry-run=client`, so `lookup` returns
nothing and the chart is rendered on the client. Under Helm 4, helm-diff passes
`--dry-run=server` instead (`cmd/helm.go` at v3.15.16, helm-diff issue 894),
and every `lookup` in the chart reads the live cluster, Secrets included.
Deployments that allow `helm diff` against a production cluster only with
client-side rendering need Helm 3. A move to Helm 4 is the deployment owner's
decision, not a routine bump. `HELM_VERSION` tracks the newest Helm 3 release
(3.22.2 at the time of writing; upstream declared 3.22 the final Helm 3 minor).
Helm 3 gets security fixes until 2027-02-10, per Helm's "Helm 3 End of Life"
post, which moved the date from November 2026; helm/helm's README still gives
the old date. After that, a Helm advisory is fixed only in Helm 4.

**Helm plugins live outside `$HOME`, and Helm 3 installs into one directory
only.** `HELM_PLUGINS` is `/usr/local/lib/helm/plugins`, root-owned, so a home
volume cannot hide helm-diff and nothing at runtime can replace it:
`helm plugin install` fails with `permission denied`, and `helm plugin update
diff` fails with `cannot get information about plugin source`, because the
plugin was unpacked rather than cloned. Helm 3 loads plugins from every
directory in a colon-separated `HELM_PLUGINS` but installs into the variable
as a single path, so with a list set, `helm plugin install` writes into a
directory named after the whole list (checked with 3.21.4). CONFIGURATION.md
shows the two-step install into `$HOME`. The variable must not name a path
under `/home/climage`: an image that derives from this one and renames the
user has to override every `ENV` that does. helm's other directories stay at
their `$HOME` defaults, and the build runs no helm command that would create
them.

The smoke test checks each pin, asks `helm diff version` as well as
`helm plugin list` because the list reads only `plugin.yaml`, and has helmfile
render a `helm create` chart through helm with `--skip-deps`. None of it can
reach a cluster or a chart repository.

**helm, helm-diff and helmfile are bumped by hand, and each bump re-checks the
other two.** Dependabot sees no `FROM` and no manifest for any of them.
helm-diff states the oldest Helm it supports in its README (3.18 at 3.15.16),
and its release notes record each move of the Helm releases its CI tests
(3.21.4 at 3.15.12, 3.22.0 from 3.15.13, 3.22.1 from 3.15.16, which dropped
3.18 from CI); helmfile states its own floor as
`HelmRequiredVersion` in `pkg/app/init.go` (3.18.6 at 1.9.0; its
`HelmDiffRecommendedVersion` is 3.15.16). The build
extracts `diff/plugin.yaml`, `diff/bin/diff` and `diff/LICENSE` by name, so a
release that moves them fails the build: 3.15.14 wrapped them in a directory
named after the archive, and 3.15.15 moved them back. Check `tar tzf` on the
new tarball before bumping. The image needs no `helmfile init`: it checks helm
and helm-diff against helmfile's own floors, which the pins meet, then offers to
install four more plugins (secrets, s3, helm-git, unittest) from their
repositories with no checksum.

**Host uid mismatch on bind mounts.** The image runs as uid 1000. On a host
where the user is not 1000, files written into a mounted `/workspace` land with
the wrong owner. The entrypoint warns rather than `chown`ing — silently
rewriting ownership of someone's source tree is worse than the warning.

**Never build arm64 under QEMU.** Emulating this image's apt layer costs tens of
minutes and burns runner time for no benefit. Both CI matrices pin each
architecture to a native runner (`ubuntu-latest` for amd64, `ubuntu-24.04-arm`
for arm64), and there is no `setup-qemu-action` in the workflow. If a third
architecture is ever added, give it a native runner or leave it out.

**Per-architecture cache scopes are mandatory.** The two native runners share
one GitHub Actions cache. Without `scope=${{ matrix.arch }}` on `cache-from` /
`cache-to`, each architecture overwrites the other's layers every run and both
lose their cache.

**`latest` is the base build; `slim`, `full` and `full-argus` are separate
tags, not suffixes.** The manifest job runs once per variant with its own tag
rules. All three non-default variants set `flavor: latest=false` — without it,
`latest=auto` would point bare `latest` at whichever of them published last on a
release and clobber the base build. Deleting any of those lines is a silent,
hard-to-notice regression.

**A `v0.x` release must not publish a bare `0` tag.** `type=semver,pattern={{major}}`
emits the major on its own, and for a 0.x version that would be `0` — a name
implying a stable line where semver promises the opposite, and one that every
later 0.x release would move. The three `{{major}}` rules are therefore guarded
with `enable=${{ !startsWith(github.ref, 'refs/tags/v0.') }}`, as
docker/metadata-action's own docs recommend. The guard becomes inert at 1.0.0
and can be dropped then; until then a 0.x release publishes `X.Y.Z` and `X.Y`
only.

**There is no `edge` tag, deliberately.** `edge` distinguishes "newest main
build" from "newest release" only when `latest` tracks releases exclusively.
This pipeline sets `latest` on `main` pushes as well, so `edge` was a duplicate
name for the same digest. Reintroducing it means first deciding whether `latest`
should stop following `main`.

**Publish pushes by digest, not by tag.** Each architecture pushes an untagged
image and uploads its digest as an artifact; the `manifest` job merges those
digests into the real tags. This is what allows two independent runners to
contribute to one multi-arch tag — do not "simplify" it into a single tagged
push, which would leave the last runner's tag overwriting the other's.

**The manifest job fetches digests by exact artifact name, because variant
names nest.** Artifacts are named `digest-<variant>-<arch>`, and the obvious
fetch — the glob `digest-<variant>-*` — matches `digest-full-argus-amd64` when
the variant is `full`. The `full` tag would then be assembled from four images,
two per architecture, with nothing in the build failing to say so. Each
architecture is therefore downloaded by its exact name. Adding an architecture
means adding a download step there as well as a matrix entry.

**The secret scan reads every branch's history, and gates the build.** The
`secret-scan` job runs `gitleaks git` without `--log-opts`, which is
`git log --all`, after a `fetch-depth: 0` checkout: every commit on every branch
and tag, not just the pull request's diff, because the repository is public and
a deleted secret stays in its history. `build-test` needs the job, so a finding
also stops the publish on `main`. A real finding means rotating the secret;
scrubbing it from history rewrites a published branch. A false positive goes in
`.gitleaks.toml` (with `[extend] useDefault = true`, or it replaces the default
rules) or as a fingerprint in `.gitleaksignore`; gitleaks reads both from the
repository root, in CI and in the hook. The version is pinned in three places:
`GITLEAKS_VERSION` plus the tarball's `GITLEAKS_SHA256` in the workflow, the
hook's `rev`, and the Dockerfile's `GITLEAKS_VERSION`, which bakes the same
release into the image. Nothing bumps any of them automatically, so move them
together.

**The hadolint hook runs the hadolint on `PATH`, whatever its `rev` says.** It
is upstream's `language: system` hook (`id: hadolint`), so `rev` selects only
the hook definition. Inside the image it runs the baked release, which is the
one CI's hadolint-action pins by digest, so a commit hook and CI judge a
Dockerfile alike. Outside the image the hook needs hadolint installed (pre-commit
fails it with "Executable `hadolint` not found" otherwise), and a different
release there can pass what CI fails, or the reverse; CI is the one that gates.
The `rev` stays at `HADOLINT_VERSION` so that it names the release the hook
runs in the image. Do not go back to `hadolint-docker`: its entry is the bare
`ghcr.io/hadolint/hadolint`, so it ignores `rev`, runs whatever `latest` is, and
needs a Docker daemon, which a climage container does not have.

**hadolint is pinned twice, and Dependabot moves only one.** The
hadolint-action SHA in `ci.yml` fixes the hadolint image CI lints with, and
`HADOLINT_VERSION` bakes the same release into the image. Dependabot's
`github-actions` updater bumps the action and knows nothing of the `ARG`, so a
hadolint-action bump needs a commit that moves `HADOLINT_VERSION` to the release
in the new tag's `Dockerfile` (its `FROM ghcr.io/hadolint/hadolint:v<version>`
line; `gh api 'repos/hadolint/hadolint-action/contents/Dockerfile?ref=<tag>'`
reads it), and the hook's `rev` to the same tag. The smoke test checks the
binary against the `ARG`, not against CI, so nothing fails when the two drift
apart, and nothing checks the `rev` at all.

**Brotli comes in three copies, and a Debian update patches only one.**
Debian's `libbrotli1` serves curl, git's HTTPS transport and the font and
image libraries. `node` and Claude Code's `claude.exe`, a Bun executable, each
link a static copy of their own, which only a Node or Claude Code release can
fix. gitleaks carries the Go port, `andybalholm/brotli`. CVE-2026-111497, a
decoder out-of-bounds write, showed the split. Debian's fix
(`1.0.9-2+deb12u1`) and Node 24.22.1 arrived with an ordinary rebuild, but
Claude Code 2.1.296 still embedded Bun 1.4.3 with a decoder older than Brotli
1.2.1. 2.1.312 embeds Bun 1.4.4 with the fix. The Go port gets the same bug
only as a panic (GHSA-c9gr-gmg4-2vqv), and gitleaks decodes `br` only with
`--max-archive-depth` set. The smoke test greps `node` and `claude.exe` for the
error-code name Brotli 1.2.1 added, so a pin back to an older release fails
CI. The SBOM attestation lists Debian's package, Node's version and gitleaks'
Go module, but not Bun's copy. A static copy shows up only when the layers are
grepped for Brotli's built-in dictionary (`timedownlifeleftbackcode`). The
Codex, uv, cargo-audit, pnpm and argus binaries carried none at the pins of
2026-10-29, nor did agy 1.5.15 on 2026-11-23, agy 1.5.29 on 2026-12-12, agy
1.6.2 on 2026-12-22 or git-lfs 3.8.1 on 2026-11-27.

**Image size is a real constraint.** The agent CLIs, `ffmpeg` and
`build-essential` dominate the footprint, and in the `full` variants the Rust
and Go toolchains join them. The CI build reports the size on every run; treat a
step change as a regression to explain.

## Technical debt / planned improvements

- No vulnerability scanning. A Trivy or Grype job on the built image is the
  obvious next CI step.
- Docker Hub's repository description is not synced from `README.md`.

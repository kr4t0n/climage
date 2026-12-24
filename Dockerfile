# syntax=docker/dockerfile:1.7
#
# climage — a batteries-included base image for CLI coding agents.
#
# Layout:
#   node (official)  -> JS/TS runtime + npm/npx, plus a pinned pnpm
#   uv + ruff        -> Python toolchain, copied from Astral's release images,
#                       plus pre-commit baked in as a uv tool
#   go + rust        -> optional compiled-language toolchains, copied from the
#                       official images; both `full` variants turn them on
#   apt layer        -> search/media/build tooling agents shell out to
#   git-lfs          -> Git LFS client from a verified release (global filters)
#   gitleaks         -> secret scanner for commit hooks, from a verified release
#   hadolint +       -> Dockerfile and workflow linters, from verified releases
#   actionlint
#   kubectl          -> optional Kubernetes client, from a verified release; both
#                       `full` variants turn it on
#   helm + helmfile  -> optional Helm 3 client with the helm-diff plugin, and
#                       helmfile, from verified releases; both `full` variants
#                       turn them on
#
# All versions are build args so they can be pinned per build and bumped by
# Dependabot in one place. See README.md for the supported matrix.

ARG NODE_VERSION=24
ARG DEBIAN_SUITE=bookworm
ARG UV_VERSION=0.12.13
ARG RUFF_VERSION=0.16.7
# Language toolchains, off by default. These four are global — declared before
# the first FROM — because the conditional stage aliases below consume them in
# `FROM`; the two INSTALL_ flags are re-declared in the final stage, where ARG
# scope starts over.
ARG GO_VERSION=1.27
ARG RUST_VERSION=1.98
ARG INSTALL_GO=false
ARG INSTALL_RUST=false

FROM ghcr.io/astral-sh/uv:${UV_VERSION} AS uv-bin
FROM ghcr.io/astral-sh/ruff:${RUFF_VERSION} AS ruff-bin

# --- Conditional toolchain sources ------------------------------------------
# COPY cannot be wrapped in a shell `if`, so the usual optional-group pattern
# does not work for a toolchain that arrives by `COPY --from`. Selecting the
# *stage* instead does: BuildKit only builds what the final image references,
# so `FROM go-${INSTALL_GO}` means an INSTALL_GO=false build never pulls the
# golang image at all, rather than pulling it and discarding the layer.
#
# The disabled arm supplies empty directories at the same paths, so the COPY in
# the final stage always has a source. It derives from the node base, which is
# pulled for the final stage anyway, so it costs nothing.
#
# INSTALL_GO/INSTALL_RUST must be exactly `true` or `false`: any other value
# fails here with an unresolvable stage name, which is the intended behaviour.
#
# hadolint cannot evaluate the interpolation, so it reads the two alias lines as
# untagged images and raises DL3006. The targets are build stages defined
# directly above, so the rule is silenced on those two lines only.
FROM node:${NODE_VERSION}-${DEBIAN_SUITE}-slim AS toolchain-absent
# The marker files keep each source directory non-empty. COPY from an empty
# directory is accepted, but the behaviour is thin ice to build the disabled
# path of every toolchain-free build on; a zero-byte file removes the question and
# leaves the disabled state visible from inside a running container.
RUN mkdir -p /usr/local/go /usr/local/rustup /usr/local/cargo \
    && touch /usr/local/go/.climage-absent \
        /usr/local/rustup/.climage-absent \
        /usr/local/cargo/.climage-absent

FROM golang:${GO_VERSION}-${DEBIAN_SUITE} AS go-true
FROM toolchain-absent AS go-false
# hadolint ignore=DL3006
FROM go-${INSTALL_GO} AS go-src

FROM rust:${RUST_VERSION}-${DEBIAN_SUITE} AS rust-true
FROM toolchain-absent AS rust-false
# hadolint ignore=DL3006
FROM rust-${INSTALL_RUST} AS rust-src

FROM node:${NODE_VERSION}-${DEBIAN_SUITE}-slim

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ARG PYTHON_VERSION=3.12
# Agent CLIs are pinned to exact versions rather than a dist-tag: both publish
# several times a week, and a floating tag makes two builds of the same commit
# produce different images. Both CLIs track their npm `latest`; Claude Code also
# publishes a slower `stable` tag, which this image deliberately does not use.
ARG INSTALL_CLAUDE_CODE=true
ARG CLAUDE_CODE_VERSION=2.1.355
ARG INSTALL_CODEX=true
ARG CODEX_VERSION=0.179.0
ARG INSTALL_SKILLS=true
ARG SKILLS_VERSION=1.12.2
ARG PNPM_VERSION=12.30.1
ARG PRE_COMMIT_VERSION=4.6.2
# The same release ci.yml scans with and the gitleaks hook in
# .pre-commit-config.yaml builds; the three pins move together.
ARG GITLEAKS_VERSION=8.30.1
# The hadolint release inside the hadolint-action ci.yml pins, so a local lint
# agrees with CI. Dependabot bumps the action, never this; see AGENTS.md.
ARG HADOLINT_VERSION=2.15.1
ARG ACTIONLINT_VERSION=1.7.12
# Heavyweight package groups, measured: media pulls 172 packages / ~409 MB
# (ffmpeg alone drags in LLVM, mesa GL drivers and a speech synthesiser), build
# tools another ~231 MB. Both default on; turn either off for a slim variant.
ARG INSTALL_MEDIA=true
ARG INSTALL_BUILD_TOOLS=true
# Headless-browser system libraries, off by default — both `full` variants turn
# them on. Deps only, no browser binary: a Playwright/Puppeteer browser build
# has to match the client library version, so baking one in would just be
# re-downloaded by any project on a different version. The libraries are the
# part that needs root, and the part that is version-agnostic.
ARG INSTALL_BROWSER=false
# First-party tooling, off by default — only the `full-argus` variant turns it on.
# Pinned to an exact release for the same reason the agent CLIs are.
ARG INSTALL_ARGUS=false
ARG ARGUS_VERSION=0.3.6
# Re-declared without a value from the global block before the first FROM: ARG
# scope restarts at every FROM, and the language blocks below need to read them.
ARG INSTALL_GO
ARG INSTALL_RUST
# cargo-audit rides with the Rust toolchain. rustsec publishes no checksum list,
# so each architecture's tarball digest is pinned here; see AGENTS.md for where
# to read them on a bump.
ARG CARGO_AUDIT_VERSION=0.22.2
ARG CARGO_AUDIT_SHA256_AMD64=7fb9497f8594b389e5fce5ef9b92db08432996895b2e0c5a0167a69ed445c428
ARG CARGO_AUDIT_SHA256_ARM64=c6603814ddaa45e51263dafd31c0ac98808f688d26f7395804f9670b0fd599dd
# Set by BuildKit; the release downloads below pick their asset by it.
ARG TARGETARCH

ENV DEBIAN_FRONTEND=noninteractive

# The official node image, Node 24 included, installs Yarn Classic next to npm.
# pnpm is this image's package manager, and a stray `yarn` in a pnpm project
# writes a second lockfile, so it goes; `corepack yarn` still runs the version a
# project's `packageManager` field names. The files stay in the base layer, so
# this saves no space, and the base's ENV YARN_VERSION cannot be unset. The node
# images for Node 26 no longer ship yarn.
RUN rm -rf /opt/yarn-v* /usr/local/bin/yarn /usr/local/bin/yarnpkg

# Documentation is dead weight in an agent image; copyright files stay for
# licence compliance. Must precede every apt install to take effect.
RUN printf '%s\n' \
        'path-exclude /usr/share/doc/*' \
        'path-include /usr/share/doc/*/copyright' \
        'path-exclude /usr/share/man/*' \
        'path-exclude /usr/share/info/*' \
        > /etc/dpkg/dpkg.cfg.d/01-climage-nodoc

# --- Bootstrap: keyring tooling needed to add the GitHub CLI apt repo --------
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        gnupg \
    && rm -rf /var/lib/apt/lists/*

RUN install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod a+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list

# --- Agent tooling ----------------------------------------------------------
# Grouped by purpose so the list stays reviewable:
#   vcs/net | search & text | media & documents | data | build | shell/process
# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        git \
        gh \
        openssh-client \
        wget \
        rsync \
        dnsutils \
        iputils-ping \
        netcat-openbsd \
        socat \
        ripgrep \
        fd-find \
        bat \
        jq \
        tree \
        file \
        less \
        diffutils \
        patch \
        moreutils \
        sqlite3 \
        unzip \
        zip \
        xz-utils \
        bzip2 \
        shellcheck \
        python3 \
        tmux \
        vim-tiny \
        procps \
        htop \
        tini \
        locales \
        tzdata \
    && if [ "${INSTALL_MEDIA}" = "true" ]; then \
        apt-get install -y --no-install-recommends \
            ffmpeg \
            imagemagick \
            poppler-utils; \
    fi \
    && if [ "${INSTALL_BUILD_TOOLS}" = "true" ]; then \
        apt-get install -y --no-install-recommends \
            build-essential \
            pkg-config; \
    fi \
    # Chromium links the ATK/AT-SPI accessibility stack and several X11
    # extensions unconditionally, headless included, so these are not optional
    # for a browser that starts at all. fonts-liberation keeps screenshots from
    # rendering as boxes. On Debian 13 the three libat* names gain a `t64`
    # suffix (the 64-bit time_t transition) — see AGENTS.md.
    && if [ "${INSTALL_BROWSER}" = "true" ]; then \
        apt-get install -y --no-install-recommends \
            libatk1.0-0 \
            libatk-bridge2.0-0 \
            libatspi2.0-0 \
            libxcomposite1 \
            libxdamage1 \
            libxfixes3 \
            libxrandr2 \
            libxkbcommon0 \
            libxext6 \
            libx11-6 \
            libxcb1 \
            libnss3 \
            libnspr4 \
            libcups2 \
            libdbus-1-3 \
            libdrm2 \
            libgbm1 \
            libasound2 \
            libpango-1.0-0 \
            libcairo2 \
            libglib2.0-0 \
            fonts-liberation; \
    fi \
    && rm -rf /var/lib/apt/lists/* \
    # Debian ships these under alternate names to avoid binary clashes.
    && ln -s "$(command -v fdfind)" /usr/local/bin/fd \
    && ln -s "$(command -v batcat)" /usr/local/bin/bat \
    && sed -i 's/^# *\(en_US.UTF-8\)/\1/' /etc/locale.gen \
    && locale-gen \
    # locale-gen compiles into /usr/lib/locale; the source definitions and
    # charmaps (~17 MB) are not needed at runtime.
    && rm -rf /usr/share/i18n

ENV LANG=en_US.UTF-8 \
    LANGUAGE=en_US:en \
    LC_ALL=en_US.UTF-8

# --- Runtime user -----------------------------------------------------------
# Rename the base image's `node` account rather than creating a second user:
# keeping uid 1000 is what makes bind-mounted host files land with sane
# ownership. Everything downstream refers to ${USERNAME}, never `node`.
#
# The primary group is Debian's stock `users` (gid 100), not a per-user group:
# a shared gid is what lets a container run under an arbitrary uid
# (`--user 5000:100`) and still reach group-readable paths. The base image's
# now-memberless `node` group is deleted, which also frees gid 1000 — so a host
# group of that gid maps to nothing here instead of silently matching.
# DL3064 pattern-matches the name `USERNAME` as a possible credential; this is a
# Unix account name with a literal value, so the rule is silenced here only.
# hadolint ignore=DL3064
ARG USERNAME=climage
ARG USERGROUP=users
RUN usermod -l "${USERNAME}" -d "/home/${USERNAME}" -m -g "${USERGROUP}" node \
    && groupdel node \
    && chown -R "${USERNAME}:${USERGROUP}" "/home/${USERNAME}"

# --- Python toolchain: uv + ruff --------------------------------------------
COPY --from=uv-bin /uv /uvx /usr/local/bin/
COPY --from=ruff-bin /ruff /usr/local/bin/ruff

# Interpreters live outside $HOME: they are large, shared across users, and a
# mounted-over home must not hide the toolchain. uv *tools* go the other way —
# see the runtime-extension block below.
ENV UV_PYTHON_INSTALL_DIR=/opt/uv/python \
    UV_LINK_MODE=copy \
    UV_COMPILE_BYTECODE=1

RUN uv python install "${PYTHON_VERSION}" \
    # Debian's own python3 stays at /usr/bin for system scripts; /usr/local/bin
    # comes first on PATH, so `python`/`python3` mean the pinned interpreter.
    && ln -sfn "$(uv python find "${PYTHON_VERSION}")" /usr/local/bin/python3 \
    && ln -sfn "$(uv python find "${PYTHON_VERSION}")" /usr/local/bin/python \
    # Tools baked into a layer live here, out of reach of a home volume: this
    # image's own pre-commit below, and anything a derived image adds by
    # pointing UV_TOOL_DIR/UV_TOOL_BIN_DIR back here. /opt/uv/bin stays on
    # PATH, so that is a one-line ENV override with no PATH surgery.
    && mkdir -p /opt/uv/tools /opt/uv/bin \
    && chown -R "${USERNAME}:${USERGROUP}" /opt/uv \
    && chmod -R a+rX /opt/uv

# pre-commit is the launcher for a project's hooks, so it comes from the image
# rather than from any project's lockfile, Python projects included; a project
# pins its hooks by `rev`. Built against the pinned interpreter, and in /opt/uv
# rather than $HOME, so the hook script `pre-commit install` writes keeps
# pointing at an interpreter that exists — unlike one installed through uvx,
# whose environment lives in a prunable cache.
RUN UV_TOOL_DIR=/opt/uv/tools UV_TOOL_BIN_DIR=/opt/uv/bin \
        uv tool install --no-cache --python "${PYTHON_VERSION}" \
        "pre-commit==${PRE_COMMIT_VERSION}" \
    && chown -R "${USERNAME}:${USERGROUP}" /opt/uv/tools /opt/uv/bin \
    && chmod -R a+rX /opt/uv/tools /opt/uv/bin

# --- Go toolchain -----------------------------------------------------------
# The same split the Python toolchain uses: the compiler lives outside $HOME so
# a volume mounted there cannot hide it, while everything Go writes at runtime
# goes under $HOME so it survives a restart. Empty when INSTALL_GO=false — see
# the conditional stages above.
COPY --from=go-src /usr/local/go /usr/local/go

# Go's defaults scatter that runtime state across ~/go, ~/.cache/go-build and
# ~/.config/go. These four pull all of it into a single directory, which is what
# makes it one thing to size, prune (`go clean -modcache`) or exclude from a
# volume snapshot — the module and build caches are the part that grows without
# bound. GOMODCACHE needs no entry: it derives from GOPATH.
#
# The cost is a deviation from the near-universal ~/go convention, so anything
# that hardcodes "$HOME/go" instead of reading `go env GOPATH` will not find it.
# One straggler is unavoidable: GOTELEMETRYDIR is a non-settable go env value
# that follows os.UserConfigDir(), so a few KB of local-only counters stay at
# ~/.config/go/telemetry. Still on the volume, just not in this directory.
ENV GOPATH=/home/${USERNAME}/.go \
    GOBIN=/home/${USERNAME}/.go/bin \
    GOCACHE=/home/${USERNAME}/.go/cache \
    GOENV=/home/${USERNAME}/.go/env

# --- Rust toolchain ---------------------------------------------------------
# rustc, cargo and friends are rustup *shims* living in $CARGO_HOME/bin, so
# CARGO_HOME has to stay outside $HOME — put it on the volume and a mounted
# home hides the commands themselves. CARGO_INSTALL_ROOT is the half that does
# belong there: it is where `cargo install` writes, and its bin directory
# precedes /opt/rust/cargo/bin on PATH.
COPY --from=rust-src --chown=${USERNAME}:${USERGROUP} /usr/local/rustup /opt/rust/rustup
COPY --from=rust-src --chown=${USERNAME}:${USERGROUP} /usr/local/cargo /opt/rust/cargo

ENV RUSTUP_HOME=/opt/rust/rustup \
    CARGO_HOME=/opt/rust/cargo \
    CARGO_INSTALL_ROOT=/home/${USERNAME}/.cargo

# The official rust image installs with `--profile minimal`, which ships neither
# clippy nor rustfmt — the two an agent reaches for constantly. rustup is
# addressed by absolute path because PATH is not extended until further down.
RUN if [ "${INSTALL_RUST}" = "true" ]; then \
        /opt/rust/cargo/bin/rustup component add clippy rustfmt \
        && chown -R "${USERNAME}:${USERGROUP}" /opt/rust; \
    fi

# cargo-audit, so `cargo audit` works without `cargo install`, which compiles for
# minutes and writes into the home volume. amd64 takes the static musl build:
# the x86_64 glibc build needs glibc 2.39 and bookworm has 2.36. There is no
# aarch64 musl build, and the aarch64 glibc one needs only 2.18.
RUN if [ "${INSTALL_RUST}" = "true" ]; then \
        case "${TARGETARCH}" in \
            amd64) target=x86_64-unknown-linux-musl; sha="${CARGO_AUDIT_SHA256_AMD64}" ;; \
            arm64) target=aarch64-unknown-linux-gnu; sha="${CARGO_AUDIT_SHA256_ARM64}" ;; \
            *) echo "cargo-audit: no release asset for ${TARGETARCH}" >&2; exit 1 ;; \
        esac \
        && name="cargo-audit-${target}-v${CARGO_AUDIT_VERSION}" \
        && tmp="$(mktemp -d)" \
        && curl -fsSL -o "${tmp}/${name}.tgz" \
            "https://github.com/rustsec/rustsec/releases/download/cargo-audit%2Fv${CARGO_AUDIT_VERSION}/${name}.tgz" \
        && echo "${sha}  ${tmp}/${name}.tgz" | sha256sum -c - \
        && tar -xzf "${tmp}/${name}.tgz" -C "${tmp}" "${name}/cargo-audit" \
        && install -m 0755 "${tmp}/${name}/cargo-audit" /usr/local/bin/cargo-audit \
        && rm -rf "${tmp}"; \
    fi

# --- Secret scanning --------------------------------------------------------
# Commit hooks call gitleaks as a binary on PATH; without one, pre-commit's
# stock gitleaks hook downloads a Go toolchain and compiles it on first use.
# Fetched from the release and checked against its checksum list, as argus is
# below. gitleaks also ships a container image, but the tarball is the artifact
# ci.yml verifies, so a bump checks one checksum file for all three pins.
RUN case "${TARGETARCH}" in \
        amd64) arch=x64 ;; \
        arm64) arch=arm64 ;; \
        *) echo "gitleaks: no release asset for ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && base="https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}" \
    && asset="gitleaks_${GITLEAKS_VERSION}_linux_${arch}.tar.gz" \
    && tmp="$(mktemp -d)" \
    && curl -fsSL "${base}/gitleaks_${GITLEAKS_VERSION}_checksums.txt" -o "${tmp}/checksums.txt" \
    && curl -fsSL "${base}/${asset}" -o "${tmp}/${asset}" \
    # Same guard as argus: an asset missing from the list yields an empty
    # check list, which sha256sum rejects.
    && awk -v a="${asset}" -v d="${tmp}" '$2 == a { print $1 "  " d "/" a }' \
         "${tmp}/checksums.txt" | sha256sum -c - \
    && tar -xzf "${tmp}/${asset}" -C "${tmp}" gitleaks \
    && install -m 0755 "${tmp}/gitleaks" /usr/local/bin/gitleaks \
    && rm -rf "${tmp}"

# --- Linters ----------------------------------------------------------------
# hadolint (Dockerfiles) and actionlint (GitHub Actions workflows) sit outside
# every project manifest: hadolint is a Haskell binary, and a repository with no
# Go code has no go.mod to hold actionlint. Both come from the release and are
# checked against its checksum list, as gitleaks is. actionlint shellchecks each
# `run:` block with the shellcheck from the apt layer.
RUN case "${TARGETARCH}" in \
        amd64) arch=x86_64 ;; \
        arm64) arch=arm64 ;; \
        *) echo "hadolint: no release asset for ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && base="https://github.com/hadolint/hadolint/releases/download/v${HADOLINT_VERSION}" \
    && asset="hadolint-linux-${arch}" \
    && tmp="$(mktemp -d)" \
    && curl -fsSL "${base}/checksums.sha256" -o "${tmp}/checksums.sha256" \
    && curl -fsSL "${base}/${asset}" -o "${tmp}/${asset}" \
    # hadolint's list prefixes each name with sha256sum's binary-mode `*`.
    && awk -v a="${asset}" -v d="${tmp}" '$2 == "*" a { print $1 "  " d "/" a }' \
         "${tmp}/checksums.sha256" | sha256sum -c - \
    && install -m 0755 "${tmp}/${asset}" /usr/local/bin/hadolint \
    && rm -rf "${tmp}"

RUN case "${TARGETARCH}" in \
        amd64|arm64) arch="${TARGETARCH}" ;; \
        *) echo "actionlint: no release asset for ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && base="https://github.com/rhysd/actionlint/releases/download/v${ACTIONLINT_VERSION}" \
    && asset="actionlint_${ACTIONLINT_VERSION}_linux_${arch}.tar.gz" \
    && tmp="$(mktemp -d)" \
    && curl -fsSL "${base}/actionlint_${ACTIONLINT_VERSION}_checksums.txt" -o "${tmp}/checksums.txt" \
    && curl -fsSL "${base}/${asset}" -o "${tmp}/${asset}" \
    && awk -v a="${asset}" -v d="${tmp}" '$2 == a { print $1 "  " d "/" a }' \
         "${tmp}/checksums.txt" | sha256sum -c - \
    && tar -xzf "${tmp}/${asset}" -C "${tmp}" actionlint \
    && install -m 0755 "${tmp}/actionlint" /usr/local/bin/actionlint \
    && rm -rf "${tmp}"

# --- pnpm -------------------------------------------------------------------
# Installed as root into /usr/local, like the agent CLIs, so a home volume
# cannot hide it. A project's `packageManager` field still wins: pnpm fetches
# and runs that version for the project, leaving this pin as the default.
RUN npm install -g "pnpm@${PNPM_VERSION}" \
    && npm cache clean --force

# --- Agent CLIs -------------------------------------------------------------
RUN if [ "${INSTALL_CLAUDE_CODE}" = "true" ]; then \
        npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}"; \
    fi \
    && if [ "${INSTALL_CODEX}" = "true" ]; then \
        npm install -g "@openai/codex@${CODEX_VERSION}"; \
    fi \
    && if [ "${INSTALL_SKILLS}" = "true" ]; then \
        npm install -g "skills@${SKILLS_VERSION}"; \
    fi \
    && npm cache clean --force

# Claude Code updates itself by default with `npm install -g`, which the runtime
# NPM_CONFIG_PREFIX below sends to the home volume — ahead on PATH, and surviving
# every image upgrade. The pinned version then silently stops being the one that
# runs. Only "1" disables it; opt back in with DISABLE_AUTOUPDATER=0.
ENV DISABLE_AUTOUPDATER=1

# Codex 0.157+ starts a background daemon on every interactive launch, running a
# copy of itself under ~/.codex/packages that a companion updater replaces from
# install.sh — the same drift, with no prompt. Its TUI also offers an update on
# every launch, pre-selected, that runs `npm install -g` into the home volume as
# Claude Code's updater did. /etc/codex/config.toml is Codex's system layer:
# below ~/.codex/config.toml, so a default rather than a lock. The top-level key
# must come before [features], or TOML reads it as a feature.
RUN if [ "${INSTALL_CODEX}" = "true" ]; then \
        mkdir -p /etc/codex \
        && printf 'check_for_update_on_startup = false\n\n[features]\ndaemon_auto_start = false\n' \
            > /etc/codex/config.toml; \
    fi

# The Antigravity CLI is a native binary, not an npm package. Its installer
# takes whatever release Google's update service names at build time, and that
# service's manifest is the only place a digest is published, for the newest
# release alone, so the SHA-512s are pinned here. The binary goes root-owned
# into /usr/local/bin: its self-updater installs into the binary's own
# directory, and skips the update when the runtime user cannot write there.
# Its ARGs sit here rather than at the top, so a bump rebuilds only this layer
# and those below it.
ARG INSTALL_ANTIGRAVITY=true
ARG ANTIGRAVITY_VERSION=1.6.2
ARG ANTIGRAVITY_BUILD=5702762789470208
ARG ANTIGRAVITY_SHA512_AMD64=97ce6d696c04f8cc871a92097c043e0f9d092298963a7ec2af8d9b5f72d83dc2b62ebb067fbf2ab8d4d06bbabb91408504dbfd24f93f557fd39d40088cdae971
ARG ANTIGRAVITY_SHA512_ARM64=5c5bdf9015fb5df32726e4e79d87ff19739288135281958f8c79291e2b14421283a454c3933600cc11dc0e4bc905bc62103d09df5b53046604afea968a35d05d
RUN if [ "${INSTALL_ANTIGRAVITY}" = "true" ]; then \
        case "${TARGETARCH}" in \
            amd64) asset=linux-x64/cli_linux_x64.tar.gz; sha="${ANTIGRAVITY_SHA512_AMD64}" ;; \
            arm64) asset=linux-arm/cli_linux_arm64.tar.gz; sha="${ANTIGRAVITY_SHA512_ARM64}" ;; \
            *) echo "agy: no release asset for ${TARGETARCH}" >&2; exit 1 ;; \
        esac \
        && tmp="$(mktemp -d)" \
        && curl -fsSL -o "${tmp}/agy.tar.gz" \
            "https://storage.googleapis.com/antigravity-public/antigravity-cli/${ANTIGRAVITY_VERSION}-${ANTIGRAVITY_BUILD}/${asset}" \
        && echo "${sha}  ${tmp}/agy.tar.gz" | sha512sum -c - \
        && tar -xzf "${tmp}/agy.tar.gz" -C "${tmp}" antigravity \
        && install -m 0755 "${tmp}/antigravity" /usr/local/bin/agy \
        && rm -rf "${tmp}"; \
    fi

# Upstream's documented off switch: it ends agy's update check before the
# directory test. Since 1.6.2 "true", "1" and "on" count, in any case; "yes"
# and "t" leave the check on.
ENV AGY_CLI_DISABLE_AUTO_UPDATE=true

# --- First-party tooling ----------------------------------------------------
# argus ships plain release binaries next to a SHASUMS256.txt manifest, so this
# fetches and verifies them directly instead of piping the project's installer
# into a shell. Two reasons, beyond the usual one: the installer resolves the
# newest release at build time — and its scan does not exclude pre-releases, so
# an unpinned build can land on an RC — and the script itself is served from a
# mutable branch. This performs the same SHA-256 check against a pinned tag.
# One binary since 0.3.6, which dropped argus-bg along with the background-task
# progress extension it served.
RUN if [ "${INSTALL_ARGUS}" = "true" ]; then \
        base="https://github.com/kr4t0n/argus/releases/download/argus-sidecar-v${ARGUS_VERSION}" \
        && asset="argus-sidecar-linux-${TARGETARCH}" \
        && tmp="$(mktemp -d)" \
        && curl -fsSL "${base}/SHASUMS256.txt" -o "${tmp}/SHASUMS256.txt" \
        && curl -fsSL "${base}/${asset}" -o "${tmp}/${asset}" \
        # awk rewrites the manifest's bare filename to the temp path, and emits
        # nothing at all if the asset is not listed — sha256sum then fails on an
        # empty check list, so an unlisted or renamed asset cannot slip through
        # unverified.
        && awk -v a="${asset}" -v d="${tmp}" '$2 == a { print $1 "  " d "/" a }' \
             "${tmp}/SHASUMS256.txt" | sha256sum -c - \
        && install -m 0755 "${tmp}/${asset}" /usr/local/bin/argus-sidecar \
        && rm -rf "${tmp}"; \
    fi

# --- Kubernetes client ------------------------------------------------------
# kubectl, off by default — both `full` variants turn it on. Pinned to the
# minor of the cluster those variants run on, not to Kubernetes' newest
# release: kubectl supports one minor of skew either way. Nothing bumps it; see
# AGENTS.md. These two ARGs sit here rather than with the pins at the top of
# the stage because BuildKit puts every ARG in the environment of each later
# RUN, so declaring them above would invalidate every cached layer below that
# point, in every variant.
ARG INSTALL_KUBECTL=false
ARG KUBECTL_VERSION=1.35.11
# dl.k8s.io publishes a bare digest beside each binary, with no file name, so
# the check line is assembled here. An empty digest makes a malformed line,
# which sha256sum rejects.
RUN if [ "${INSTALL_KUBECTL}" = "true" ]; then \
        case "${TARGETARCH}" in \
            amd64|arm64) arch="${TARGETARCH}" ;; \
            *) echo "kubectl: no release binary for ${TARGETARCH}" >&2; exit 1 ;; \
        esac \
        && base="https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/${arch}" \
        && tmp="$(mktemp -d)" \
        && curl -fsSL "${base}/kubectl.sha256" -o "${tmp}/kubectl.sha256" \
        && curl -fsSL "${base}/kubectl" -o "${tmp}/kubectl" \
        && printf '%s  %s\n' "$(cat "${tmp}/kubectl.sha256")" "${tmp}/kubectl" \
            | sha256sum -c - \
        && install -m 0755 "${tmp}/kubectl" /usr/local/bin/kubectl \
        && rm -rf "${tmp}"; \
    fi

# --- Helm -------------------------------------------------------------------
# helm, the helm-diff plugin and helmfile, off by default — both `full` variants
# turn them on. helm stays on the 3.x line: under Helm 4, `helm diff upgrade`
# renders with --dry-run=server unless told otherwise, so a chart's `lookup`
# calls read the live cluster, where Helm 3 renders on the client. See
# AGENTS.md. Each version ARG sits right before its RUN, for the cache reason
# kubectl's do, so a bump rebuilds only its own layer and those below it.
ARG INSTALL_HELM=false
ARG HELM_VERSION=3.22.2
# get.helm.sh serves a `.sha256sum` beside each tarball, in sha256sum's own
# format. awk keeps the asset's line, and a file without one fails the check.
RUN if [ "${INSTALL_HELM}" = "true" ]; then \
        case "${TARGETARCH}" in \
            amd64|arm64) arch="${TARGETARCH}" ;; \
            *) echo "helm: no release asset for ${TARGETARCH}" >&2; exit 1 ;; \
        esac \
        && asset="helm-v${HELM_VERSION}-linux-${arch}.tar.gz" \
        && tmp="$(mktemp -d)" \
        && curl -fsSL "https://get.helm.sh/${asset}.sha256sum" -o "${tmp}/${asset}.sha256sum" \
        && curl -fsSL "https://get.helm.sh/${asset}" -o "${tmp}/${asset}" \
        && awk -v a="${asset}" -v d="${tmp}" '$2 == a { print $1 "  " d "/" a }' \
            "${tmp}/${asset}.sha256sum" | sha256sum -c - \
        && tar -xzf "${tmp}/${asset}" -C "${tmp}" "linux-${arch}/helm" \
        && install -m 0755 "${tmp}/linux-${arch}/helm" /usr/local/bin/helm \
        && rm -rf "${tmp}"; \
    fi

# helm finds plugins only in HELM_PLUGINS, whose default is under $HOME, where a
# home volume would hide them. This directory is outside it and root-owned, like
# /usr/local/bin, so neither `helm plugin install` nor `helm plugin update` can
# replace the pinned helm-diff. CONFIGURATION.md shows how to add a plugin.
ENV HELM_PLUGINS=/usr/local/lib/helm/plugins
ARG HELM_DIFF_VERSION=3.15.16
# The release tarball holds the plugin as helm loads it: plugin.yaml and the
# binary, under diff/. Unpacking it is the whole install. `helm plugin install`
# from the repository would run the plugin's install hook instead, which fetches
# the newest release's binary with no checksum. --no-same-owner keeps the files
# root's rather than the uid the release was packed as.
RUN if [ "${INSTALL_HELM}" = "true" ]; then \
        case "${TARGETARCH}" in \
            amd64|arm64) arch="${TARGETARCH}" ;; \
            *) echo "helm-diff: no release asset for ${TARGETARCH}" >&2; exit 1 ;; \
        esac \
        && base="https://github.com/databus23/helm-diff/releases/download/v${HELM_DIFF_VERSION}" \
        && asset="helm-diff-linux-${arch}.tgz" \
        && tmp="$(mktemp -d)" \
        && curl -fsSL "${base}/helm-diff_${HELM_DIFF_VERSION}_checksums.txt" -o "${tmp}/checksums.txt" \
        && curl -fsSL "${base}/${asset}" -o "${tmp}/${asset}" \
        && awk -v a="${asset}" -v d="${tmp}" '$2 == a { print $1 "  " d "/" a }' \
            "${tmp}/checksums.txt" | sha256sum -c - \
        && mkdir -p "${HELM_PLUGINS}" \
        && tar -xzf "${tmp}/${asset}" -C "${HELM_PLUGINS}" --no-same-owner \
            diff/plugin.yaml diff/bin/diff diff/LICENSE \
        && rm -rf "${tmp}"; \
    fi

# helmfile runs the helm and helm-diff above, so it needs no `helmfile init`,
# which installs helm and plugins of its own choosing when they are missing.
ARG HELMFILE_VERSION=1.9.0
RUN if [ "${INSTALL_HELM}" = "true" ]; then \
        case "${TARGETARCH}" in \
            amd64|arm64) arch="${TARGETARCH}" ;; \
            *) echo "helmfile: no release asset for ${TARGETARCH}" >&2; exit 1 ;; \
        esac \
        && base="https://github.com/helmfile/helmfile/releases/download/v${HELMFILE_VERSION}" \
        && asset="helmfile_${HELMFILE_VERSION}_linux_${arch}.tar.gz" \
        && tmp="$(mktemp -d)" \
        && curl -fsSL "${base}/helmfile_${HELMFILE_VERSION}_checksums.txt" -o "${tmp}/checksums.txt" \
        && curl -fsSL "${base}/${asset}" -o "${tmp}/${asset}" \
        && awk -v a="${asset}" -v d="${tmp}" '$2 == a { print $1 "  " d "/" a }' \
            "${tmp}/checksums.txt" | sha256sum -c - \
        && tar -xzf "${tmp}/${asset}" -C "${tmp}" helmfile \
        && install -m 0755 "${tmp}/helmfile" /usr/local/bin/helmfile \
        && rm -rf "${tmp}"; \
    fi

# --- Git LFS ----------------------------------------------------------------
# Debian bookworm ships git-lfs 3.3.0 (Go 1.19), which carries four unfixed
# High CVEs (CVE-2026-105803, -105802, -69261, -69260). Install upstream's
# static release binary instead, verified against SHA-256 digests pinned from
# the release's PGP-signed sha256sums.asc, and register the global filters in
# /etc/gitconfig as Debian's package did. The ARGs sit right before this RUN so
# a future bump invalidates nothing above it.
ARG GIT_LFS_VERSION=3.8.1
ARG GIT_LFS_SHA256_AMD64=e72cf723a4a660438862282e8aecf3885fc8123e88bfcad534cf6b941a354b75
ARG GIT_LFS_SHA256_ARM64=67895dd77b63329796bc5efdd47b57f218e1f7b98717ebaf936a8238dbcaec0f
RUN case "${TARGETARCH}" in \
        amd64) arch=amd64; sha="${GIT_LFS_SHA256_AMD64}" ;; \
        arm64) arch=arm64; sha="${GIT_LFS_SHA256_ARM64}" ;; \
        *) echo "git-lfs: no release asset for ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && asset="git-lfs-linux-${arch}-v${GIT_LFS_VERSION}.tar.gz" \
    && tmp="$(mktemp -d)" \
    && curl -fsSL -o "${tmp}/${asset}" \
        "https://github.com/git-lfs/git-lfs/releases/download/v${GIT_LFS_VERSION}/${asset}" \
    && echo "${sha}  ${tmp}/${asset}" | sha256sum -c - \
    && tar -xzf "${tmp}/${asset}" -C "${tmp}" "git-lfs-${GIT_LFS_VERSION}/git-lfs" \
    && install -m 0755 "${tmp}/git-lfs-${GIT_LFS_VERSION}/git-lfs" /usr/local/bin/git-lfs \
    && git lfs install --system --skip-repo \
    && rm -rf "${tmp}"

# Everything the unprivileged user installs at runtime lands in $HOME, so a
# volume mounted there carries it across container restarts: npm globals in
# .npm-global, pnpm globals in .local/share/pnpm, uv tools in .uv. Every one of
# these bin dirs precedes /usr/local/bin on PATH.
# pnpm 11+ puts global bins in $PNPM_HOME/bin, not $PNPM_HOME as pnpm 10 did,
# and refuses `pnpm add -g` unless that exact directory is on PATH.
ENV NPM_CONFIG_PREFIX=/home/${USERNAME}/.npm-global \
    PNPM_HOME=/home/${USERNAME}/.local/share/pnpm \
    UV_TOOL_DIR=/home/${USERNAME}/.uv/tools \
    UV_TOOL_BIN_DIR=/home/${USERNAME}/.uv/bin
# Runtime-install directories first, then the toolchains they extend.
ENV PATH=/home/${USERNAME}/.npm-global/bin:/home/${USERNAME}/.local/share/pnpm/bin:/home/${USERNAME}/.uv/bin:/home/${USERNAME}/.go/bin:/home/${USERNAME}/.cargo/bin:/opt/uv/bin:/opt/rust/cargo/bin:/usr/local/go/bin:${PATH}

# Debian's /etc/profile overwrites PATH wholesale, so a login shell
# (`bash -lc ...`, as agents often spawn) would lose the directories above.
# Every entry added to ENV PATH must be mirrored here, in the same order.
RUN printf 'export PATH="%s/bin:%s/bin:%s:%s:%s/bin:/opt/uv/bin:/opt/rust/cargo/bin:/usr/local/go/bin:$PATH"\n' \
        "${NPM_CONFIG_PREFIX}" "${PNPM_HOME}" "${UV_TOOL_BIN_DIR}" "${GOBIN}" "${CARGO_INSTALL_ROOT}" \
        > /etc/profile.d/10-climage-path.sh \
    && chmod 0644 /etc/profile.d/10-climage-path.sh \
    && mkdir -p "${NPM_CONFIG_PREFIX}" "${PNPM_HOME}/bin" "${UV_TOOL_DIR}" "${UV_TOOL_BIN_DIR}" \
        "${GOBIN}" "${CARGO_INSTALL_ROOT}/bin" \
        "/home/${USERNAME}/.cache" /workspace \
    && chown -R "${USERNAME}:${USERGROUP}" "/home/${USERNAME}" /workspace

# Record which optional groups this image was built with, so the smoke test can
# require exactly what is meant to be present and users can introspect a pull.
# The git-lfs, linter, kubectl, Helm and agy pins go along, for the smoke test
# to check each binary against.
RUN printf 'INSTALL_MEDIA=%s\nINSTALL_BUILD_TOOLS=%s\nINSTALL_BROWSER=%s\nINSTALL_CLAUDE_CODE=%s\nINSTALL_CODEX=%s\nINSTALL_ANTIGRAVITY=%s\nINSTALL_SKILLS=%s\nINSTALL_ARGUS=%s\nINSTALL_GO=%s\nINSTALL_RUST=%s\nINSTALL_KUBECTL=%s\nINSTALL_HELM=%s\nGIT_LFS_VERSION=%s\nHADOLINT_VERSION=%s\nACTIONLINT_VERSION=%s\nKUBECTL_VERSION=%s\nHELM_VERSION=%s\nHELM_DIFF_VERSION=%s\nHELMFILE_VERSION=%s\nANTIGRAVITY_VERSION=%s\n' \
        "${INSTALL_MEDIA}" "${INSTALL_BUILD_TOOLS}" "${INSTALL_BROWSER}" \
        "${INSTALL_CLAUDE_CODE}" "${INSTALL_CODEX}" "${INSTALL_ANTIGRAVITY}" \
        "${INSTALL_SKILLS}" "${INSTALL_ARGUS}" "${INSTALL_GO}" "${INSTALL_RUST}" \
        "${INSTALL_KUBECTL}" "${INSTALL_HELM}" \
        "${GIT_LFS_VERSION}" "${HADOLINT_VERSION}" "${ACTIONLINT_VERSION}" \
        "${KUBECTL_VERSION}" "${HELM_VERSION}" "${HELM_DIFF_VERSION}" \
        "${HELMFILE_VERSION}" "${ANTIGRAVITY_VERSION}" \
        > /etc/climage-build.env

COPY --chmod=0755 scripts/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY --chmod=0755 scripts/climage-idle.sh /usr/local/bin/climage-idle
COPY --chmod=0755 scripts/climage-npx.js /usr/local/bin/climage-npx
# climage-npx runs npm's npx by this path, so a base image that moves it has to
# fail here.
RUN test "$(readlink -f /usr/local/bin/npx)" = /usr/local/lib/node_modules/npm/bin/npx-cli.js \
    && ln -sfn climage-npx /usr/local/bin/npx

USER ${USERNAME}
WORKDIR /workspace

# SHELL must be exported here, not in the entrypoint: `docker exec` bypasses the
# entrypoint, and bash only sets SHELL as an unexported variable. Without it,
# agents that spawn "$SHELL" fall back to /bin/sh, which is dash.
ENV UV_CACHE_DIR=/home/${USERNAME}/.cache/uv \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    NODE_ENV=development \
    SHELL=/bin/bash

# tini reaps the zombies long-lived agent sessions leave behind.
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/entrypoint.sh"]
# Not a plain `bash`: with a terminal climage-idle execs one anyway, but without
# one (a Kubernetes pod, a detached container) bash would read EOF and exit,
# looking like a crash. Parking there instead lets orchestrators run the image
# unmodified — no keep-alive command in the manifest. See scripts/climage-idle.sh.
CMD ["climage-idle"]

# Populated by CI from docker/metadata-action; see .github/workflows/ci.yml.
ARG VERSION=dev
ARG REVISION=unknown
ARG CREATED=unknown
LABEL org.opencontainers.image.title="climage" \
      org.opencontainers.image.description="Base image for CLI coding agents: Node.js, Python (uv/ruff), and common command-line tooling." \
      org.opencontainers.image.source="https://github.com/kr4t0n/climage" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.created="${CREATED}"

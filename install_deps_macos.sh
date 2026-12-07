#!/usr/bin/env bash
# Prepare a clean macOS host to run run_ocaml_bench_gc_sweep.sh: Xcode CLT, Homebrew
# packages, opam >= 2.2, the running-ng tools switch, pyyaml, and clones of the two
# benchmark repos beside this one. Benchmark runtimes and olly are not built here;
# running-ng builds them per config.
# Set BENCHES_DIR / MACRO_BENCHES_DIR to use checkouts you already have;
# an existing directory is never touched.
# Hardware counters need mperf (github.com/tmcgilchrist/mperf) installed setuid
# root. This builds it at a pinned commit; --setuid-mperf also installs it, calling
# sudo for that step only. Without it PerfAndOllyAttach yields no counters ("none"
# backend); olly and rusage still work.
# Usage: bash install_deps_macos.sh [--setuid-mperf]   (or bash install_deps.sh, which dispatches)

set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "ERROR: This script is for macOS only. Use install_deps_linux.sh on Linux." >&2
    exit 1
fi

SETUID_MPERF=0
for arg in "$@"; do
    case "$arg" in
        --setuid-mperf) SETUID_MPERF=1 ;;
        *) echo "ERROR: unknown option: $arg" >&2; exit 1 ;;
    esac
done

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PARENT_DIR="$(cd "$ROOT_DIR/.." && pwd)"
BENCHES_DIR="${BENCHES_DIR:-$PARENT_DIR/micro-benches}"
MACRO_BENCHES_DIR="${MACRO_BENCHES_DIR:-$PARENT_DIR/macro-benches}"
# Not "5.4.0": this is the name running.switches and the FreeBSD installer declare.
OPAM_SWITCH="${OPAM_SWITCH:-running-ng-tools}"
OCAML_VERSION="${OCAML_VERSION:-5.4.0}"
MPERF_REPO="${MPERF_REPO:-https://github.com/tmcgilchrist/mperf.git}"
MPERF_COMMIT="${MPERF_COMMIT:-861821a84aff6facf25351a33374be51c473d93e}"
MPERF_DIR="${MPERF_DIR:-$HOME/.cache/running-ng/mperf}"
MPERF_BIN=/usr/local/bin/mperf

# The ~/.opam directory format requires >= 2.2.
OPAM_MIN_VERSION="2.2.0"

red()   { printf '\033[1;31m%s\033[0m\n' "$*"; }
green() { printf '\033[1;32m%s\033[0m\n' "$*"; }
blue()  { printf '\033[1;34m%s\033[0m\n' "$*"; }
warn()  { printf '\033[1;33mWARNING: %s\033[0m\n' "$*"; }

step() { blue "==> $*"; }
ok()   { green "    OK: $*"; }

# Clone at its default branch, or leave an existing checkout alone: it may be a
# pinned one (the bench service points the bench dirs at its own).
clone_if_missing() {
    local url="$1" dir="$2"
    if [[ -d "$dir" ]]; then
        ok "$(basename "$dir") found at $dir"
    else
        echo "  Cloning $url into $dir ..."
        git clone --quiet "$url" "$dir"
        ok "$(basename "$dir") cloned to $dir"
    fi
}

# GNU sort -V (gsort from coreutils) when available.
_sort_V() {
    if command -v gsort &>/dev/null; then
        gsort -V
    else
        sort -V
    fi
}
version_ge() {
    printf '%s\n%s\n' "$2" "$1" | _sort_V | head -1 | grep -qx "$2"
}

ncpu() {
    sysctl -n hw.ncpu 2>/dev/null || echo 4
}

# 1. Xcode Command Line Tools
step "Checking Xcode Command Line Tools"

if xcode-select -p &>/dev/null; then
    ok "Xcode CLT installed at $(xcode-select -p)"
else
    echo "  Installing Xcode Command Line Tools..."
    echo "  (A system dialog may appear — click 'Install' and wait.)"
    xcode-select --install 2>/dev/null || true
    until xcode-select -p &>/dev/null; do
        sleep 5
    done
    ok "Xcode CLT installed"
fi

# 2. Homebrew
step "Checking Homebrew"

if ! command -v brew &>/dev/null; then
    echo "  Homebrew not found — installing..."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    # Apple Silicon vs Intel prefix.
    if [[ -f /opt/homebrew/bin/brew ]]; then
        eval "$(/opt/homebrew/bin/brew shellenv)"
    elif [[ -f /usr/local/bin/brew ]]; then
        eval "$(/usr/local/bin/brew shellenv)"
    fi
fi

if ! command -v brew &>/dev/null; then
    red "ERROR: Homebrew installation failed or not on PATH"
    exit 1
fi

ok "Homebrew ready"

# 3. System packages (Homebrew)
step "Installing system packages via Homebrew"

BREW_PKGS=(
    autoconf                # needed by OxCaml's configure.ac
    git
    curl
    python3
    gmp                     # zarith, pidigits5 (equivalent of libgmp-dev)
    pkg-config
    cmake                   # olly's vendored hdr_histogram
    libffi                  # olly's vendored ctypes-foreign
    coreutils   # gsort -V
    rsync
    unzip
)

# `brew list <name>` resolves aliases (python3, pkg-config); a grep of the list does not.
TO_INSTALL=()
for pkg in "${BREW_PKGS[@]}"; do
    if ! brew list --formula "$pkg" &>/dev/null; then
        TO_INSTALL+=("$pkg")
    fi
done

if [[ ${#TO_INSTALL[@]} -gt 0 ]]; then
    echo "  Installing: ${TO_INSTALL[*]}"
    brew install "${TO_INSTALL[@]}"
else
    ok "All Homebrew packages already installed"
fi

step "Building mperf at ${MPERF_COMMIT:0:7}"

if [[ ! -d "$MPERF_DIR/.git" ]]; then
    git clone --quiet "$MPERF_REPO" "$MPERF_DIR"
fi
if [[ "$(git -C "$MPERF_DIR" rev-parse HEAD)" != "$MPERF_COMMIT" ]]; then
    git -C "$MPERF_DIR" fetch --quiet "$MPERF_REPO"
    git -C "$MPERF_DIR" checkout --quiet --detach "$MPERF_COMMIT"
fi
# The CLI is one C file. Compile it as mperf's bin/dune does, rather than with
# dune, which would need the opam switch set up further down.
cc -O2 -Wall -Wextra -std=c11 -o "$MPERF_DIR/mperf" "$MPERF_DIR/mperf.c"
ok "mperf built in $MPERF_DIR"

# setuid root lets it count without sudo; mperf drops root before running anything.
mperf_installed() {
    [[ -u $MPERF_BIN && $(stat -f %u "$MPERF_BIN") == 0 ]] \
        && cmp -s "$MPERF_DIR/mperf" "$MPERF_BIN"
}
MPERF_INSTALL=(sh -c "install -m 755 '$MPERF_DIR/mperf' $MPERF_BIN \
    && chown root:wheel $MPERF_BIN && chmod u+s $MPERF_BIN")
if ! mperf_installed && [[ $SETUID_MPERF -eq 1 ]]; then
    echo "  Installing $MPERF_BIN setuid root (sudo) ..."
    sudo "${MPERF_INSTALL[@]}"
fi
if mperf_installed; then
    ok "$MPERF_BIN is setuid root: perf_grp1/2/3 record hardware counters"
else
    warn "$MPERF_BIN is missing, out of date or not setuid root:"
    warn "perf_grp1/2/3 record olly and rusage only. To install it, either rerun"
    warn "  bash $0 --setuid-mperf"
    warn "or run"
    warn "  sudo install -m 755 $MPERF_DIR/mperf $MPERF_BIN"
    warn "  sudo chown root:wheel $MPERF_BIN && sudo chmod u+s $MPERF_BIN"
fi
warn "Do not use time_stats (needs GNU time) or olly_gc (expects olly on PATH)."

# 4. opam (>= 2.2)
step "Checking opam"

find_best_opam() {
    local best="" best_ver="0.0.0"
    for candidate in $(which -a opam 2>/dev/null) /opt/homebrew/bin/opam /usr/local/bin/opam; do
        [[ -x "$candidate" ]] || continue
        local ver
        ver=$("$candidate" --version 2>/dev/null) || continue
        if version_ge "$ver" "$best_ver"; then
            best="$candidate"
            best_ver="$ver"
        fi
    done
    echo "$best"
}

OPAM_BIN=$(find_best_opam)
OPAM_VER=""
if [[ -n "$OPAM_BIN" ]]; then
    OPAM_VER=$("$OPAM_BIN" --version)
fi

if [[ -z "$OPAM_BIN" ]] || ! version_ge "$OPAM_VER" "$OPAM_MIN_VERSION"; then
    if [[ -z "$OPAM_BIN" ]]; then
        echo "  opam not found — installing via Homebrew"
    else
        echo "  opam $OPAM_VER found but >= $OPAM_MIN_VERSION required — upgrading"
    fi
    brew install opam || brew upgrade opam
    OPAM_BIN=$(find_best_opam)
    if [[ -z "$OPAM_BIN" ]]; then
        red "ERROR: opam installation failed"
        exit 1
    fi
    OPAM_VER=$("$OPAM_BIN" --version)
    if ! version_ge "$OPAM_VER" "$OPAM_MIN_VERSION"; then
        red "ERROR: opam $OPAM_VER still below required $OPAM_MIN_VERSION"
        exit 1
    fi
fi

echo "  Using opam: $OPAM_BIN (version $OPAM_VER)"

ok "opam ready"

# 5. Switches

step "Provisioning running-ng's opam switches"
# running.switches is the single declaration of the tools switch.
OPAM_BIN="$OPAM_BIN" \
    PYTHONPATH="$ROOT_DIR/src" python3 -m running.switches ensure \
        --compiler "$OCAML_VERSION"
# The rest concerns running-ng's own switches, which live in its own opam root.
export OPAMROOT="$(PYTHONPATH="$ROOT_DIR/src" python3 -m running.switches root)"

step "Pre-installing benchmark packages in $OPAM_SWITCH"

BUILD_TOOLS=(
    dune
    ocamlfind
    opam-compiler   # provisions runtime switches via `opam compiler create`
    processor   # ocaml-processor-dump topology for CpuPin and the manifest; optional
)

# Pre-warm only: the ~/micro-benches build scripts install their own deps; this speeds up first runs.
BENCH_PKGS=(
    domainslib
    zarith num              # zarith, benchmarksgame (pidigits5, binarytrees5)
    lwt                     # chameneos, thread-lwt
    decompress              # test_decompress
    bigstringaf checkseum   # decompress deps
    yojson camlp-streams    # ydump
)

# BUILD_TOOLS are provisioned by running.switches; only the pre-warm is left.
ALL_PKGS=("${BENCH_PKGS[@]}")

echo "  Installing: ${ALL_PKGS[*]}"
"$OPAM_BIN" install --switch="$OPAM_SWITCH" --yes "${ALL_PKGS[@]}"

ok "OCaml packages installed"

# opam compiler plugin
step "Verifying the opam compiler plugin"
# running.switches registers the link; this checks it resolves. Without it `opam compiler
# create` dies with "unknown command 'compiler'" (no tty to prompt). No --switch: the
# invalid source is rejected in argument parsing, so nothing can be created.
if "$OPAM_BIN" compiler create "invalid/source#nope" </dev/null 2>&1 \
        | grep -q "unknown command"; then
    red "ERROR: the opam 'compiler' plugin does not resolve, so runtime"
    red "switches cannot be provisioned and no sweep can run."
    red "Try: PYTHONPATH=$ROOT_DIR/src python3 -m running.switches status"
    exit 1
fi
ok "opam compiler plugin resolves"

# 6. Python dependencies
step "Installing Python dependencies"

pip3 install --user --quiet pyyaml 2>/dev/null \
    || pip3 install --quiet --break-system-packages pyyaml 2>/dev/null \
    || pip3 install --quiet pyyaml
ok "pyyaml installed"

# 7. Benchmarks
step "Checking benchmark repositories"

clone_if_missing https://github.com/ocaml-bench/micro-benches.git "$BENCHES_DIR"
clone_if_missing https://github.com/ocaml-bench/macro-benches.git "$MACRO_BENCHES_DIR"

# 8. Verify
step "Verifying installation"

ERRORS=0

check_cmd() {
    if command -v "$1" &>/dev/null; then
        ok "$1"
    else
        red "MISSING: $1"
        ERRORS=$((ERRORS + 1))
    fi
}

check_file() {
    if [[ -e "$1" ]]; then
        ok "$1"
    else
        red "MISSING: $1"
        ERRORS=$((ERRORS + 1))
    fi
}

eval "$("$OPAM_BIN" env --switch="$OPAM_SWITCH" --set-switch)"

echo "  System commands:"
check_cmd python3
check_cmd git
check_cmd autoconf
check_cmd make
check_cmd cc
check_cmd "$OPAM_BIN"
check_cmd brew

echo "  OCaml tools (from switch $OPAM_SWITCH):"
check_cmd dune
check_cmd ocamlfind
check_cmd ocamlopt

echo "  Files:"
check_file "$BENCHES_DIR"
check_file "$MACRO_BENCHES_DIR"
check_file "$ROOT_DIR/src/running/config/examples/baseline_micro.yml"

echo "  Python modules:"
python3 -c "import yaml" 2>/dev/null && ok "pyyaml" || {
    red "MISSING: pyyaml"
    ERRORS=$((ERRORS + 1))
}

echo "  OCaml packages:"
for pkg in dune ocamlfind domainslib zarith lwt decompress yojson; do
    if "$OPAM_BIN" list --installed --short "$pkg" --switch="$OPAM_SWITCH" 2>/dev/null | grep -qx "$pkg"; then
        ok "$pkg"
    else
        red "MISSING: $pkg"
        ERRORS=$((ERRORS + 1))
    fi
done

echo ""
if [[ $ERRORS -eq 0 ]]; then
    green "All dependencies installed successfully!"
    echo ""
    echo "To run the benchmark sweep:"
    echo "  $ROOT_DIR/run_ocaml_bench_gc_sweep.sh"
    echo ""
    echo "Before the first macro run, vendor macro-benches' dependencies (slow, once):"
    echo "  make -C $MACRO_BENCHES_DIR setup"
    echo ""
    echo "Notes:"
    echo "  - Use perf_grp1/2/3 as on Linux: they count with mperf when it is"
    echo "    installed setuid root (--setuid-mperf), and otherwise record olly and"
    echo "    rusage only."
    echo "    time_stats and olly_gc do not work on macOS."
    echo "  - The first run will take longer as it builds OCaml/OxCaml runtimes."
    echo "    Each compiler gets its own opam root under $(dirname "$OPAMROOT")/,"
    echo "    reused while its identity matches (python3 -m running.opam_roots list)."
    echo "  - Edit the config file to enable/disable benchmark suites:"
    echo "    $ROOT_DIR/src/running/config/examples/baseline_micro.yml"
    echo "  - The opam switch '$OPAM_SWITCH' should be active when running benchmarks"
    echo "    that need dune/ocamlfind (with_packages, with_deps, multicore suites)."
    echo "    Run: export OPAMROOT=$OPAMROOT; eval \$($OPAM_BIN env --switch=$OPAM_SWITCH --set-switch)"
else
    red "$ERRORS dependency check(s) failed — see above for details."
    exit 1
fi

#!/bin/zsh
# Fetch (or adopt) a CEF binary distribution and build libcef_dll_wrapper.a.
# Usage: scripts/bootstrap-cef.sh                   # the engine to use (below), linked as ThirdParty/cef/current
#        scripts/bootstrap-cef.sh --arch x86_64     # the same for Intel Macs, linked as ThirdParty/cef/current-x86_64;
#                                                   # --arch universal links both arches' engines, made into one by
#                                                   # scripts/universal-cef.py, as current-universal. --arch arm64 (the
#                                                   # default) is today's current. DEW_ARCH=... does the same. Each arch
#                                                   # has its own link, so bootstrapping one never changes another's.
#        scripts/bootstrap-cef.sh --engine stock    # CEF's stock build from CEF's CDN, without Dew's Chromium patches
#                                                   # (DEW_ENGINE=stock does the same)
#        scripts/bootstrap-cef.sh --engine published  # the engine Config/public-engine pins, and fail if it pins none
#        scripts/bootstrap-cef.sh --dist DIR        # use a custom CEF distribution (e.g. one you built from source)
#        scripts/bootstrap-cef.sh --stock VER       # download a CEF version's stock build (e.g.
#          156.0.15+gcf671c0+chromium-156.0.8078.80) into ThirdParty/cef and build its wrapper; ThirdParty/cef/current is
#          left alone (scripts/build-codec-cef.sh takes its headers and wrapper)
# Which engine, with no option: a source-built dist in ThirdParty/cef (scripts/build-codec-cef.sh's _codecs_patched,
# then _codecs), else the engine Config/public-engine pins (a Dew release's engine with Dew's Chromium patches, from this
# repository's releases, its SHA-256 checked; refused on a mismatch), else CEF's stock build. HACKING.md, "Dew's
# Chromium patches", says what each one means.
# Release tooling reads the CEF_VERSION line below to pick the release engine: keep its form.
set -euo pipefail
ROOT="${0:A:h:h}"
CEF_VERSION="158.0.7+g8900448+chromium-158.0.8127.108"
CEF_DIR="$ROOT/ThirdParty/cef"
# Per arch: CEF's platform name in its dist names, the link the app builds against
# (project.yml's DEW_CEF_LINK_<arch>) and the suffix of Config/public-engine's keys for it.
typeset -A CEF_PLATFORM=(arm64 macosarm64 x86_64 macosx64)
typeset -A CEF_LINK=(arm64 current x86_64 current-x86_64 universal current-universal)
typeset -A PIN_SUFFIX=(arm64 "" x86_64 _x86_64)
dist_name() { print -r -- "cef_binary_${CEF_VERSION}_${CEF_PLATFORM[$1]}" }
ENGINE_BIN="Release/Chromium Embedded Framework.framework/Chromium Embedded Framework"
WRAPPER="build/libcef_dll_wrapper/libcef_dll_wrapper.a"
mkdir -p "$CEF_DIR" "$ROOT/ThirdParty/downloads"
# A command whose status matters doesn't run inside `$(...)` here: suspended and resumed while it runs (Ctrl-Z then fg),
# zsh 5.9 reports a command substitution as exiting with the stop or continue signal's number, though its output is
# right.

# Downloads and unpacks the stock dist $1 (a dist name) into $CEF_DIR unless it's there.
# A version CEF hasn't marked stable yet is on the CDN only as <name>_beta.tar.bz2, which unpacks to <name>_beta/
# (158.0.3 on 2026-11-17; 158.0.7 is stable). The stable name is tried first and the beta one only when the CDN has
# no stable file (404). The folder always gets the plain name, which build-codec-cef.sh and the publisher's release
# engine (<name>_codecs_patched_official) build on.
download_stock() {
  local name="$1"
  [[ -d "$CEF_DIR/$name" ]] && return 0
  local archive="$ROOT/ThirdParty/downloads/${name}.tar.bz2"
  if [[ ! -f "$archive" ]]; then
    local channel url code
    for channel in "" _beta; do
      url="https://cef-builds.spotifycdn.com/${name//+/%2B}${channel}.tar.bz2"
      echo "Downloading $url"
      # The HTTP code goes through a file beside the download, which `$(<file)` reads (it runs nothing): in `$(...)`, a
      # suspended download read as a failed one. The engine's path below goes back in REPLY for the same reason.
      if curl -fL --retry 3 -o "$archive.part" -w '%{http_code}' "$url" >| "$archive.code"; then
        rm -f "$archive.code"; mv "$archive.part" "$archive"
        break
      fi
      code="$(<"$archive.code")"; rm -f "$archive.part" "$archive.code"
      [[ "$code" == 404 && -z "$channel" ]] || { echo "couldn't download $url (HTTP ${code:-none})" >&2; exit 1; }
    done
  fi
  tar -xjf "$archive" -C "$CEF_DIR"
  [[ -d "$CEF_DIR/$name" ]] || mv "$CEF_DIR/${name}_beta" "$CEF_DIR/$name"
}

# Whether the Mach-O $1 has the slice $2.
has_slice() { [[ " $(lipo -archs "$1" 2>/dev/null) " == *" $2 "* ]] }

# Builds the dist $1's libcef_dll_wrapper.a for arch $2 (arm64 or x86_64) unless it has that slice already (a universal
# dist's wrapper has both, and links into either arch's build; FORCE_WRAPPER=1 builds it again). Refuses a dist whose
# engine lacks the arch: building its wrapper for another arch would leave that dist broken for its own.
build_wrapper() {
  local dist="$1" arch="${2:-arm64}"
  local wrapper="$dist/build/libcef_dll_wrapper/libcef_dll_wrapper.a"
  has_slice "$dist/$ENGINE_BIN" "$arch" || { echo "${dist:t}'s engine has no $arch slice: it isn't an engine for $arch" >&2; exit 1; }
  if [[ ! -f "$wrapper" || "${FORCE_WRAPPER:-0}" == "1" ]] || ! has_slice "$wrapper" "$arch"; then
    command -v cmake >/dev/null || brew install cmake ninja
    [[ -f "$wrapper" ]] && rm -rf "$dist/build"
    mkdir -p "$dist/build"
    (cd "$dist/build" && cmake -G Ninja -DPROJECT_ARCH="$arch" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 .. >/dev/null && ninja libcef_dll_wrapper)
  fi
  ls -la "$wrapper"
}

# The pinned engine for arch $1 (Config/public-engine: url, sha256, dist and uuid for arm64, url_x86_64 and so on for
# x86_64; cef_version for both), unpacked once into ThirdParty/cef/published/<uuid>/<dist>: sets REPLY to that dist's
# path, or to nothing when the pin names no engine for this arch and CEF_VERSION (why on stderr). A download whose
# SHA-256 isn't the pinned one is deleted and refused.
pin() { sed -n "s/^$1=//p" "$ROOT/Config/public-engine" 2>/dev/null | head -1; }
published_engine() {
  local arch="$1" k="${PIN_SUFFIX[$1]}"
  local url="$(pin url$k)" sha="$(pin sha256$k)" dist="$(pin dist$k)" uuid="$(pin uuid$k)" version="$(pin cef_version)"
  REPLY=""
  if [[ -z "$url" ]]; then
    echo "Config/public-engine pins no $arch engine yet" >&2; return 0
  fi
  if [[ -z "$sha" || -z "$dist" || -z "$uuid" ]]; then
    echo "Config/public-engine is incomplete for $arch (url$k, sha256$k, dist$k and uuid$k are all needed)" >&2; exit 1
  fi
  # They name paths under ThirdParty: only their own forms, so nothing in the pin can reach outside it.
  if [[ ! "$uuid" =~ '^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$' ]] ||
     [[ "$dist" != cef_binary_*_${CEF_PLATFORM[$arch]}* || "$dist" == */* || "$dist" == *..* ]] ||
     [[ ! "$sha" =~ '^[0-9a-f]{64}$' ]] ||
     [[ ! "${url:t}" =~ '^[A-Za-z0-9][A-Za-z0-9._+-]*$' || "${url:t}" == *..* ]]; then
    echo "Config/public-engine is malformed for $arch: uuid must be a UUID, dist a cef_binary_*_${CEF_PLATFORM[$arch]}*" \
      "folder name, sha256 64 hex digits and the url end in a plain file name" >&2
    exit 1
  fi
  if [[ "$version" != "$CEF_VERSION" ]]; then
    echo "Config/public-engine pins an engine for CEF $version; this checkout builds with CEF $CEF_VERSION" >&2; return 0
  fi
  local dest="$CEF_DIR/published/$uuid"
  if [[ "$(cat "$dest/$dist/.dew-engine-sha256" 2>/dev/null)" != "$sha" ]]; then
    local archive="$ROOT/ThirdParty/downloads/${url:t}"
    if [[ ! -f "$archive" ]]; then
      echo "Downloading $url" >&2
      curl -fL --retry 3 -o "$archive.part" "$url" >&2 || {
        rm -f "$archive.part"
        echo "couldn't download the pinned engine; DEW_ENGINE=stock make bootstrap takes CEF's stock build instead" >&2
        exit 1
      }
      mv "$archive.part" "$archive"
    fi
    local got="$(shasum -a 256 "$archive" | cut -d' ' -f1)"
    if [[ "$got" != "$sha" ]]; then
      rm -f "$archive"
      echo "refusing $url: its SHA-256 is $got, Config/public-engine pins $sha (the download is deleted)" >&2
      exit 1
    fi
    rm -rf "$dest" "$dest.part"; mkdir -p "$dest.part"
    tar -xzf "$archive" -C "$dest.part" >&2
    [[ -d "$dest.part/$dist" ]] || { echo "the pinned engine has no $dist folder" >&2; exit 1; }
    print -r -- "$sha" > "$dest.part/$dist/.dew-engine-sha256"
    mv "$dest.part" "$dest"
  fi
  REPLY="$dest/$dist"
}

ENGINE="${DEW_ENGINE:-auto}"
ARCH="${DEW_ARCH:-arm64}"
DIST=""
STOCK_VERSION=""
while (( $# )); do
  case "$1" in
    --stock) STOCK_VERSION="${2:?CEF version}"; shift ;;
    --dist)
      # An absolute path: ThirdParty/cef/current links to it, and a relative one would resolve from ThirdParty/cef.
      DIST="${${2:?dist dir}:A}"
      [[ -d "$DIST" ]] || { echo "no CEF distribution at $DIST" >&2; exit 1; }
      shift ;;
    --engine) ENGINE="${2:?auto, published or stock}"; shift ;;
    --arch) ARCH="${2:?arm64, x86_64 or universal}"; shift ;;
    *) echo "usage: ${0:t} [--arch arm64|x86_64|universal] [--engine auto|published|stock] [--dist DIR] | --stock VERSION [--arch A]" >&2; exit 2 ;;
  esac
  shift
done
[[ "$ENGINE" == (auto|published|stock) ]] || { echo "DEW_ENGINE / --engine is auto, published or stock, not $ENGINE" >&2; exit 2; }
[[ "$ARCH" == (arm64|x86_64|universal) ]] || { echo "DEW_ARCH / --arch is arm64, x86_64 or universal, not $ARCH" >&2; exit 2; }

if [[ -n "$STOCK_VERSION" ]]; then
  [[ "$ARCH" != universal ]] || { echo "--stock: one arch at a time (arm64 or x86_64)" >&2; exit 2; }
  STOCK_NAME="cef_binary_${STOCK_VERSION}_${CEF_PLATFORM[$ARCH]}"
  download_stock "$STOCK_NAME"
  build_wrapper "$CEF_DIR/$STOCK_NAME" "$ARCH"
  exit 0
fi

# The dist for arch $1 (arm64 or x86_64), with no --dist: a source-built dist (scripts/build-codec-cef.sh: the patched
# proprietary-codec build, else the older unpatched codec build; only with no --engine), else the pinned engine, else
# CEF's stock build. Says which on stderr and sets REPLY to its path.
choose_dist() {
  local arch="$1" name="$(dist_name "$1")" dist=""
  local codec="$CEF_DIR/${name}_codecs"
  if [[ "$ENGINE" == auto && -d "${codec}_patched" ]]; then dist="${codec}_patched"
  elif [[ "$ENGINE" == auto && -d "$codec" ]]; then dist="$codec"; fi
  if [[ -z "$dist" && "$ENGINE" != stock ]]; then
    published_engine "$arch"; dist="$REPLY"   # a refused or failed download stops the script, never falls back to stock
    if [[ -z "$dist" && "$ENGINE" == published ]]; then
      echo "--engine published: there is no pinned $arch engine to use" >&2; exit 1
    fi
    [[ -n "$dist" ]] && echo "Engine ($arch): Dew's release engine $(pin uuid${PIN_SUFFIX[$arch]}), with its Chromium patches" >&2
  fi
  if [[ -z "$dist" ]]; then
    dist="$CEF_DIR/$name"
    download_stock "$name" >&2
    echo "Engine ($arch): CEF's stock build, without Dew's Chromium patches (HACKING.md, \"Dew's Chromium patches\")" >&2
  fi
  REPLY="$dist"
}

LINK="$CEF_DIR/${CEF_LINK[$ARCH]}"
if [[ "$ARCH" == universal && -z "$DIST" ]]; then
  # Both arches' engines, of the same kind (both stock, both the same source-built kind, or both pinned): a universal
  # app with Dew's patches on one chip and not the other would behave differently on the two.
  choose_dist arm64; arm="$REPLY"; choose_dist x86_64; x64="$REPLY"
  build_wrapper "$arm" arm64; build_wrapper "$x64" x86_64
  kind_arm="${${arm:t}/_macosarm64/}"; kind_x64="${${x64:t}/_macosx64/}"
  [[ "$kind_arm" == "$kind_x64" ]] || {
    echo "--arch universal: the arm64 engine is ${arm:t} but the x86_64 one is ${x64:t}; a universal app needs the same" \
      "engine for both (DEW_ENGINE=stock takes CEF's stock build for both)" >&2
    exit 1
  }
  DIST="${arm:h}/${${arm:t}/_macosarm64/_macosuniversal}"
  [[ "${arm:h}" == "${x64:h}" ]] || DIST="$CEF_DIR/universal/${${arm:h}:t}+${${x64:h}:t}/${${arm:t}/_macosarm64/_macosuniversal}"
  # Made again only when either arch's engine or wrapper, or the merge script, changed (a merge is a minute's lipo of
  # two engines), and only kept while it really has both slices in its engine and wrapper.
  # Each part's status is set aside (`|| true`): only its output counts, and a part left short when one did fail makes
  # the stamp differ, so the merge runs again.
  mtimes="$(stat -f %m "$arm/$ENGINE_BIN" "$x64/$ENGINE_BIN" "$arm/$WRAPPER" "$x64/$WRAPPER" | tr '\n' ' ')" || true
  merge_script="$(shasum -a 256 "$ROOT/scripts/universal-cef.py" | cut -d' ' -f1)" || true
  stamp="${arm:A}|${x64:A}|$mtimes|$merge_script"
  if [[ "$(cat "$DIST/.dew-universal-sources" 2>/dev/null)" == "$stamp" ]] &&
     has_slice "$DIST/$ENGINE_BIN" arm64 && has_slice "$DIST/$ENGINE_BIN" x86_64 &&
     has_slice "$DIST/$WRAPPER" arm64 && has_slice "$DIST/$WRAPPER" x86_64; then
    echo "Engine (universal): ${DIST:t} is up to date"
  else
    python3 "$ROOT/scripts/universal-cef.py" "$arm" "$x64" "$DIST"
    print -r -- "$stamp" > "$DIST/.dew-universal-sources"
  fi
elif [[ -z "$DIST" ]]; then
  choose_dist "$ARCH"; DIST="$REPLY"
fi

# Never link an engine for another arch (a --dist, say): an arch's link always holds an engine with its slices.
for a in ${=${${ARCH:#universal}:-arm64 x86_64}}; do
  has_slice "$DIST/$ENGINE_BIN" $a || { echo "${DIST:t}'s engine has no $a slice: not linked as ${LINK:t}" >&2; exit 1; }
done
ln -sfn "$DIST" "$LINK"
echo "CEF ($ARCH): ${LINK:t} -> $(readlink "$LINK")"

if [[ "$ARCH" == universal ]]; then
  for a in arm64 x86_64; do
    has_slice "$LINK/$ENGINE_BIN" $a || { echo "--arch universal: ${LINK:A}'s engine has no $a slice" >&2; exit 1; }
  done
  has_slice "$LINK/$WRAPPER" arm64 && has_slice "$LINK/$WRAPPER" x86_64 ||
    { echo "--arch universal: ${LINK:A} has no universal libcef_dll_wrapper.a (scripts/universal-cef.py makes one)" >&2; exit 1; }
  ls -la "$LINK/$WRAPPER"
else
  build_wrapper "$LINK" "$ARCH"
fi

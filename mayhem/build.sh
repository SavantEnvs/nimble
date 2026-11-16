#!/usr/bin/env bash
#
# mayhem/build.sh - build Nimble's fuzz targets and its test suite.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem, and is re-run offline
# by the PATCH tier after `git clean -ffdX`. The base image exports the build contract:
#   CC, CXX             clang / clang++ (reached by name through PATH)
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer
#   SANITIZER_FLAGS     ASan + UBSan, halting
#   STANDALONE_FUZZ_MAIN  LLVM's run-once driver (C source)
#   SRC                 /mayhem
#
# Nimble is built by its own CMake project, unchanged: mayhem/CMakeLists.txt adds the repo's
# top-level CMakeLists.txt as a subdirectory and only appends the harness targets. That project
# builds the `velox` and `openzl` submodules from the checkout as part of the same build. What the
# upstream build would otherwise download (folly, simdjson, xsimd, fsst, googletest) is pre-built / pre-fetched
# under /opt/toolchains/deps by the Dockerfile and found from there, so nothing here touches the
# network.
#
# One build tree, _build/mayhem (gitignored upstream, so `git clean -ffdX` removes it): everything
# from the checkout compiled once with $SANITIZER_FLAGS; produces /mayhem/fuzz_*,
# /mayhem/fuzz_*-standalone and the gtest binaries mayhem/test.sh runs.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) - it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# SANITIZER_FLAGS uses `=` (not `:=`): an explicit EMPTY value builds with no sanitizers.
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${STANDALONE_FUZZ_MAIN:=/opt/mayhem/StandaloneFuzzTargetMain.c}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
: "${SRC:=/mayhem}"
export CC CXX

# UBSan's `alignment` check is relaxed, and only that one. Nimble's decoders (and Velox's) read
# and write multi-byte integers at arbitrary byte offsets of a stream through casted pointers on
# purpose - the format is packed and the code targets x86-64/aarch64, where that is well defined in
# practice. The check fires on the first value of nearly every valid stream, so with halting
# sanitizers no input would get past it. ASan and every other UBSan check stay on and halting.
FUZZ_SANITIZER_FLAGS="$SANITIZER_FLAGS"
case "$SANITIZER_FLAGS" in
  *undefined*) FUZZ_SANITIZER_FLAGS="$SANITIZER_FLAGS -fno-sanitize=alignment" ;;
esac

# Coverage feedback for Nimble's own libraries (mayhem/CMakeLists.txt applies it to dwio/ only).
FUZZ_COVERAGE_FLAGS=""
case "$LIB_FUZZING_ENGINE" in
  *-fsanitize=fuzzer*) FUZZ_COVERAGE_FLAGS="-fsanitize=fuzzer-no-link" ;;
esac

cd "$SRC"

# ---- dependencies cached in the image (SPEC 6.2 item 19) -------------------------------------
DEPS=/opt/toolchains/deps
PREFIX_PATH=""
for d in "$DEPS"/*/; do
  [ -d "${d}lib" ] || [ -d "${d}include" ] || continue
  PREFIX_PATH="${PREFIX_PATH:+$PREFIX_PATH;}${d%/}"
done
FSST_SRC="$(ls -d "$DEPS"/fsst-*/src 2>/dev/null | head -1)"
GTEST_SRC="$(ls -d "$DEPS"/googletest-*/src 2>/dev/null | head -1)"
[ -n "$PREFIX_PATH" ] && [ -n "$FSST_SRC" ] && [ -n "$GTEST_SRC" ] || {
  echo "build.sh: $DEPS is missing the cached dependencies (folly/simdjson/xsimd/fsst/googletest)" >&2
  exit 1
}

# Velox's flag helper autodetects the CPU from /proc/cpuinfo unless CPU_TARGET is set; pin it to
# what upstream's Makefile uses (`CPU_TARGET ?= "avx"`) so the build does not depend on the host
# and matches the flags folly was compiled with.
export CPU_TARGET=avx

# Configure options. Upstream's Makefile passes CMAKE_BUILD_TYPE=Release and
# VELOX_ENABLE_GEO=OFF; the rest keeps dependency resolution inside the image:
#   VELOX_DEPENDENCY_SOURCE=SYSTEM  find_package only - a missing dependency is a configure error,
#                                   never a download
#   gtest_SOURCE=BUNDLED            the one exception, and what upstream's build does too: the
#                                   top-level CMakeLists.txt asks for lower-case `gtest`, which only
#                                   Velox's bundled googletest satisfies
#   FETCHCONTENT_*                  fsst and googletest come from the pre-fetched sources
#   CMAKE_FIND_PACKAGE_TARGETS_GLOBAL  Nimble's libraries link protobuf::libprotobuf, which Velox's
#                                   CMakeLists.txt looks up; with a system protobuf that imported
#                                   target would otherwise be visible inside velox/ only
#   CMAKE_CXX_SCAN_FOR_MODULES=OFF  nothing here uses C++20 modules; without this, CMake >= 3.28
#                                   runs clang-scan-deps over every C++20 source
#   VELOX_ENABLE_CCACHE=OFF         no compiler launcher: the compiler is reached by name, and the
#                                   grader supplies its own cache
COMMON_ARGS=(
  -GNinja
  -DCMAKE_BUILD_TYPE=Release
  -DVELOX_ENABLE_GEO=OFF
  -DVELOX_ENABLE_CCACHE=OFF
  -DVELOX_DEPENDENCY_SOURCE=SYSTEM
  -DCMAKE_FIND_PACKAGE_TARGETS_GLOBAL=ON
  -DCMAKE_CXX_SCAN_FOR_MODULES=OFF
  "-DCMAKE_PREFIX_PATH=$PREFIX_PATH"
  -DFETCHCONTENT_FULLY_DISCONNECTED=ON
  "-DFETCHCONTENT_SOURCE_DIR_FSST=$FSST_SRC"
  -Dgtest_SOURCE=BUNDLED
  "-DFETCHCONTENT_SOURCE_DIR_GOOGLETEST=$GTEST_SRC"
  -Wno-dev
)

# mayhem/lsan_off.cc (__lsan_is_turned_off() -> 1) is compiled with the sanitizer flags and linked
# into every fuzz and -standalone binary: leak detection off, ASan/UBSan on (SPEC 6.2 item 15).
[ -f "$SRC/mayhem/lsan_off.cc" ] || { echo "build.sh: mayhem/lsan_off.cc is missing" >&2; exit 1; }

# ---- one tree: sanitized project + harnesses + standalone reproducers + the test suite ---------
# Velox, OpenZL and Nimble are compiled ONCE (an earlier layout compiled them twice, once sanitized
# for the fuzzers and once plain for the tests: ~19 GB and about an hour on 16 cores, too big for
# the CI runner). Everything is compiled with $SANITIZER_FLAGS. Release semantics (NDEBUG), like the
# build that ships: debug-only checks stay out of the way so a bad read reaches the sanitizer
# instead of being turned into an exception first. -O1 keeps backtraces readable.
#
# Debug info (DWARF 3 throughout): Nimble's own libraries (dwio/) and the harnesses get the full
# $DEBUG_FLAGS (mayhem/CMakeLists.txt adds them per target, after the global flags, so they win);
# the bundled Velox/OpenZL code gets line tables only - backtraces still resolve file:line in it,
# and the objects and the static links are several times smaller.
DEP_DEBUG_FLAGS="-gline-tables-only -gdwarf-3"
case "$DEBUG_FLAGS" in *-gdwarf-*) ;; *) DEP_DEBUG_FLAGS="-gline-tables-only" ;; esac
[ -n "$DEBUG_FLAGS" ] || DEP_DEBUG_FLAGS=""

FUZZERS=(fuzz_velox_reader fuzz_selective_reader fuzz_encoding fuzz_encoding_legacy fuzz_deserializer)
FUZZ_TARGETS=()
for f in "${FUZZERS[@]}"; do FUZZ_TARGETS+=("$f" "$f-standalone"); done

# A subset of upstream's gtest suites: the ones covering the code the harnesses fuzz (common,
# encodings, serializer/deserializer, tablet). mayhem/test-suites.txt is the list test.sh runs too.
mapfile -t TEST_TARGETS < <(grep -v '^#' mayhem/test-suites.txt | sed '/^$/d')
[ "${#TEST_TARGETS[@]}" -gt 0 ] || { echo "build.sh: mayhem/test-suites.txt lists no tests" >&2; exit 1; }

# Links of the statically linked, sanitized binaries are the memory peaks; cap how many run at once
# (MAYHEM_LINK_JOBS, default 2) so a small CI runner does not run out of memory. Velox defines the
# pool (link_job_pool, sized by its MAX_LINK_JOBS option); CMAKE_JOB_POOL_LINK puts every link in it.
: "${MAYHEM_LINK_JOBS:=2}"

# -DNDEBUG_SANITIZER: absl (Debian's prebuilt libabsl) turns on swisstable/btree "generations" in
# its headers whenever it sees ASan, but the prebuilt library was compiled without them, so the
# inlined header code reads a generation pointer the library never set (UBSan: "load of null
# pointer of type 'GenerationType'" in raw_hash_set.h, failing nimble_{encodings,serializer,tablet}_tests).
# absl's documented opt-out keeps the header and the library in the same configuration.
FUZZ_SANITIZER_FLAGS="$FUZZ_SANITIZER_FLAGS -DNDEBUG_SANITIZER"

cmake -S mayhem -B _build/mayhem "${COMMON_ARGS[@]}" \
  -DMAYHEM_BUILD_FUZZERS=ON \
  -DMAYHEM_BUILD_SEEDGEN=ON \
  "-DMAX_LINK_JOBS=$MAYHEM_LINK_JOBS" \
  -DCMAKE_JOB_POOL_LINK=link_job_pool \
  -DCMAKE_C_FLAGS="$FUZZ_SANITIZER_FLAGS $DEP_DEBUG_FLAGS $COVERAGE_FLAGS" \
  -DCMAKE_CXX_FLAGS="$FUZZ_SANITIZER_FLAGS $DEP_DEBUG_FLAGS $COVERAGE_FLAGS" \
  -DCMAKE_C_FLAGS_RELEASE="-O1 -DNDEBUG" \
  -DCMAKE_CXX_FLAGS_RELEASE="-O1 -DNDEBUG" \
  -DMAYHEM_DEBUG_FLAGS="$DEBUG_FLAGS" \
  -DMAYHEM_COVERAGE_FLAGS="$FUZZ_COVERAGE_FLAGS" \
  -DMAYHEM_FUZZ_ENGINE="$LIB_FUZZING_ENGINE" \
  -DMAYHEM_STANDALONE_MAIN="$STANDALONE_FUZZ_MAIN" \
  -DMAYHEM_LSAN_OFF="$SRC/mayhem/lsan_off.cc"
cmake --build _build/mayhem -j"$MAYHEM_JOBS" --target "${FUZZ_TARGETS[@]}" "${TEST_TARGETS[@]}" mayhem_gen_seeds
# Publish the fuzzers at the repo root (/mayhem/<fuzzer>, /mayhem/<fuzzer>-standalone). Hard
# links, not copies: each binary statically links the sanitized Velox.
for t in "${FUZZ_TARGETS[@]}"; do
  ln -f "_build/mayhem/bin/$t" "$SRC/$t" 2>/dev/null \
    || install -m 0755 "_build/mayhem/bin/$t" "$SRC/$t"
done

echo "build.sh: built ${#FUZZERS[@]} fuzz targets (+standalone) and ${#TEST_TARGETS[@]} test binaries"

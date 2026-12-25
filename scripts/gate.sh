#!/bin/sh
# Everything that must hold for a commit to become main. hooks/gate-main runs it on an export of the commit and records
# the result; hooks/reference-transaction lets main move only to a recorded one.
#
#   scripts/gate.sh [REV]              check the commit REV (default HEAD) and record the result; run it on the task
#                                      branch before merging. Uncommitted work is not looked at.
#   scripts/gate.sh --checks [NAME...] the checks alone, all or those named, on the files of the current directory;
#                                      records nothing. CI runs this.
#   scripts/gate.sh --toolchain        what decides the result besides the files, as lines; part of the record's key
#
# Checks, by name:
#   lists    every Zig file with a test is in build.zig's list, so that "zig build test" runs it
#   fmt      zig fmt --check
#   shell    syntax of the shell scripts and hooks, and shellcheck where it is installed
#   edn      grammar.edn is valid EDN, where sedn is installed
#   targets  the library and its tests compile for x86_64 Linux and 32-bit ARM Linux, the library alone for arm64 Linux and
#            macOS, and a big-endian target is refused with the reason; nothing is run
#   gate     the gate's own test, scripts/gate_test.py
#   fuzz     the stage-1 differential fuzzer, 200,000 cases, and that it catches a classifier without any one plane
#   test     zig build test: every test file ran, and no test failed
# All of them run even when one fails; test runs beside the others. What could not run is printed as SKIPPED and
# written to $GATE_REPORT as "skip<tab>NAME<tab>WHY", which keeps the record from being a full pass.
# From hooks/gate-main: GATE_REPORT, and fd 3 for the short report.
set -u
root='build.zig src test scripts'
linux64=x86_64-linux-musl
linux32=arm-linux-musleabihf
library_alone='aarch64-linux-musl aarch64-macos'
big_endian=s390x-linux-musl

case ${1:-} in
  --checks) shift ;;
  --toolchain)
    version() { # NAME COMMAND...: its first line, or "none"
      name=$1; shift
      if line=$("$@" 2>/dev/null | head -n 1) && [ -n "$line" ]; then echo "$name $line"; else echo "$name none"; fi
    }
    version system uname -srm
    version zig zig version
    version git git --version
    version python3 python3 --version
    version sedn sedn --version
    version shellcheck sh -c 'shellcheck --version | grep ^version:'
    exit 0
    ;;
  -*) echo "usage: scripts/gate.sh [REV | --checks [NAME...] | --toolchain]" >&2; exit 2 ;;
  *)
    # main's own hooks/gate-main does the work, as in the hook: a branch's version of it counts once it is merged.
    driver=$(mktemp "${TMPDIR:-/tmp}/clz-reader-gate-main.XXXXXX") || exit 2
    trap 'rm -f "$driver"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    GIT_NO_REPLACE_OBJECTS=1 git cat-file blob refs/heads/main:hooks/gate-main >"$driver" 2>/dev/null ||
      cat "$(dirname "$0")/../hooks/gate-main" >"$driver" || exit 2
    /bin/sh "$driver" run "$@"
    exit
    ;;
esac

{ true >&3; } 2>/dev/null || exec 3>&2
report=${GATE_REPORT:-/dev/null}
tmp=$(mktemp -d "${TMPDIR:-/tmp}/clz-reader-checks.XXXXXX") || exit 1
tmp=$(cd "$tmp" && pwd -P) || exit 1
beside= # the pid of zig build test, while it runs beside the other checks
trap '[ -z "$beside" ] || kill "$beside" 2>/dev/null; rm -rf "$tmp"' EXIT
trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
failed=0
has() { command -v "$1" >/dev/null 2>&1; }
skip() { printf 'skip\t%s\t%s\n' "$1" "$2" >>"$report"; echo "SKIPPED $1: $2"; echo "SKIPPED $1: $2" >&3; } # NAME WHY

# A local cache of its own, never the caller's. Zig answers a test run from its cache by the binary alone, and the tests
# read test/corpus at run time: with a damaged corpus and a warm cache "zig build test" succeeds and has run nothing.
export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/zig}"
export ZIG_LOCAL_CACHE_DIR="$tmp/zig-cache"
mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR" || exit 1

# On macOS the builds and the tests can neither reach the network nor write outside their own folders.
profile=
if has sandbox-exec; then
  profile="(version 1)(allow default)(deny network-outbound (remote ip))(deny file-write*)
    (allow file-write* (subpath \"/dev\") (subpath \"$(pwd -P)\") (subpath \"$tmp\") (subpath \"$(cd "$ZIG_GLOBAL_CACHE_DIR" && pwd -P)\"))"
fi
confined() { # COMMAND...: replaces the shell, so call it in ( ) or with &
  [ -z "$profile" ] || set -- sandbox-exec -p "$profile" "$@"
  exec "$@"
}

result() { # NAME STATUS START OUTPUT
  if [ "$2" = 0 ]; then word=ok; else word=FAILED; failed=1; fi
  line="$word $1 ($(($(date +%s) - $3)) s)"
  echo "== $1"; cat "$4"; echo "$line"
  echo "$line" >&3
  [ $word = ok ] || excerpt "$4" | sed 's/^/  | /' >&3
}
excerpt() { # of a failed check: the tests that failed, by name, else the end of the output
  grep -E "^error: '.*' failed" "$1" || grep -v '^SKIPPED ' "$1" | tail -n 40
}
step() { # NAME, which is also the function
  from=$(date +%s)
  "check_$1" >"$tmp/out" 2>&1 </dev/null
  result "$1" $? "$from" "$tmp/out"
}

test_files() { for f in test/*_test.zig; do [ ! -f "$f" ] || echo "$f"; done; }
check_lists() {
  test_files >"$tmp/tests"
  [ -s "$tmp/tests" ] || { echo "no test/*_test.zig was found"; return 1; }
  # a file with a test block under any other name, or in src/, would be passed over without a word
  find src test -name '*.zig' -exec grep -lE '^test( +["A-Za-z_@]| *\{)' {} + >>"$tmp/tests"
  bad=0
  sort -u "$tmp/tests" >"$tmp/listed"
  while IFS= read -r f; do
    grep -qxF "    \"$f\"," build.zig || { echo "$f has tests and is not in test_files of build.zig, so nothing runs it"; bad=1; }
  done <"$tmp/listed"
  return $bad
}

# shellcheck disable=SC2086 # a list of names
check_fmt() { zig fmt --check $root; }

check_shell() {
  find hooks scripts -type f ! -name '*.py' ! -name '*.zig' | sort >"$tmp/sh"
  [ -s "$tmp/sh" ] || { echo "no script was found"; return 1; }
  bad=0
  while IFS= read -r f; do
    case $(head -n 1 "$f") in
      '#!'*bash) bash -n "$f" || bad=1 ;;
      '#!'*[/\ ]sh) sh -n "$f" || bad=1 ;;
      *) echo "$f: its first line names no shell"; bad=1 ;;
    esac
    ! has shellcheck || shellcheck -S warning "$f" || bad=1
  done <"$tmp/sh"
  has shellcheck || skip shellcheck 'not installed; the syntax was checked'
  return $bad
}

check_edn() {
  [ -s grammar.edn ] || { echo "there is no grammar.edn"; return 1; }
  if has sedn; then sedn --check grammar.edn; else skip grammar.edn 'sedn is not installed'; fi
}

check_targets() {
  mkdir -p "$tmp/bin"
  bad=0
  pool=0
  for target in $linux64 $linux32; do
    # The whole way to a program for the entry points that take a pool, which is null where work_pool.SUPPORTED is false.
    (confined zig build-exe -target $target -femit-bin="$tmp/bin/$target" --dep clz_reader \
      -Mroot=scripts/gate_targets.zig -Mclz_reader=src/root.zig) || { echo "scripts/gate_targets.zig: does not compile for $target"; bad=1; }
    for f in $(test_files); do
      # work_pool.zig: where SUPPORTED is false, callers must not reference the pool's methods, and these tests do.
      if [ $target = $linux32 ] && grep -q 'WorkPool\.create' "$f"; then pool=$((pool + 1)); continue; fi
      # Semantic analysis alone, as the LLVM backend sees it: tape_index.zig has the SSSE3 classifier only there.
      (confined zig test -target $target -fllvm -fno-emit-bin --test-no-exec -lc --dep clz_reader \
        -Mroot="$f" -Mclz_reader=src/root.zig) || { echo "$f: does not compile for $target"; bad=1; }
    done
  done
  for target in $library_alone; do
    (confined zig build-exe -target $target -femit-bin="$tmp/bin/$target" --dep clz_reader \
      -Mroot=scripts/gate_targets.zig -Mclz_reader=src/root.zig) || { echo "scripts/gate_targets.zig: does not compile for $target"; bad=1; }
  done
  # The planes and the newline scan take bit i for byte i, which is wrong there: no program, and the reason in words.
  if (confined zig build-exe -target $big_endian -femit-bin="$tmp/bin/$big_endian" --dep clz_reader \
    -Mroot=scripts/gate_targets.zig -Mclz_reader=src/root.zig) >"$tmp/big" 2>&1; then
    echo "$big_endian: compiles, and would read wrongly"; bad=1
  elif ! grep -q 'error: .*little-endian' "$tmp/big"; then
    cat "$tmp/big"; echo "$big_endian: refused, but not for its byte order"; bad=1
  fi
  echo "$pool test files start a WorkPool and are left out for $linux32, which has none"
  return $bad
}

check_gate() {
  python3 -B scripts/gate_test.py >"$tmp/gate" 2>&1; rc=$?
  cat "$tmp/gate"
  [ $rc = 0 ] || return 1
  grep -q '^Ran [1-9]' "$tmp/gate" || { echo "scripts/gate_test.py ran no test"; return 1; }
  ! grep -q 'skipped=' "$tmp/gate" || { echo "scripts/gate_test.py skipped tests"; return 1; }
}

check_fuzz() {
  (confined zig build fuzz-tape -- --cases 200000) >"$tmp/fuzz" 2>&1; rc=$?
  cat "$tmp/fuzz"
  [ $rc = 0 ] || return 1
  grep -q '^ok: 200000 cases' "$tmp/fuzz" || { echo "the fuzzer did not report 200000 cases"; return 1; }
  # and that it sees something: a classifier with one plane left out, for each plane
  (confined zig build fuzz-tape -- --cases 1000 --fault all) >"$tmp/fuzz" 2>&1; rc=$?
  grep -E 'caught|error' "$tmp/fuzz"
  [ $rc = 0 ] && grep -q '^each of [1-9][0-9]* faults was caught' "$tmp/fuzz" || { echo "the fuzzer missed a broken classifier"; return 1; }
}

start_test() {
  test_from=$(date +%s)
  confined zig build test --summary all >"$tmp/unit" 2>&1 </dev/null &
  beside=$!
}
check_test() { # STATUS of zig build test, whose output is in $tmp/unit
  cat "$tmp/unit"
  [ "$1" = 0 ] || return 1
  # "Build Summary: 27/27 steps succeeded; 255/256 tests passed (1 skipped)", then a line for each file:
  # "+- run test 18 pass, 1 skip (19 total) 5s MaxRSS:8M"
  # shellcheck disable=SC2046 # two numbers
  set -- $(sed -n 's/^Build Summary: .*; \([0-9]*\)\/\([0-9]*\) tests passed.*/\1 \2/p' "$tmp/unit")
  [ $# = 2 ] && [ "$1" -gt 0 ] || { echo "zig build test ran no test"; return 1; }
  ran=$(grep -cE '^[ |]*\+- run test [1-9][0-9]* pass' "$tmp/unit")
  files=$(test_files | wc -l)
  [ "$ran" -ge "$files" ] || { echo "only $ran of $((files)) test files ran a test"; return 1; }
  [ "$1" = "$2" ] || skip 'zig build test' "$(($2 - $1)) of $2 tests skipped themselves"
}
finish_test() {
  wait "$beside"; rc=$?
  beside=
  check_test $rc >"$tmp/out" 2>&1
  result test $? "$test_from" "$tmp/out"
}

all='lists fmt shell edn targets gate fuzz test'
[ $# != 0 ] || set -- $all
for name; do
  case " $all " in *" $name "*) ;; *) echo "no check is called $name; there are: $all" >&2; exit 2 ;; esac
done
case " $* " in *' test '*) start_test ;; esac
for name; do [ "$name" = test ] || step "$name"; done
[ -z "$beside" ] || finish_test
exit $failed

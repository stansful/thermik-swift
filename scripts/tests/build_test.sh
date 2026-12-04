#!/usr/bin/env bash
# Tests scripts/lib/build.sh with a failing xcodebuild stub: no Xcode, no repository writes.
# The Release invocation must pin the universal architecture contract instead of relying on runner defaults.
# check() evaluates single-quoted conditions on purpose: variables and commands run when the check executes.
# shellcheck disable=SC2016
set -u
trap "" PIPE

HERE="$(cd "$(dirname "$0")" && pwd -P)"
BASH_BIN="${TEST_BASH:-bash}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/thermik-build-test.XXXXXX")"
if [ -z "${KEEP:-}" ]; then trap 'rm -rf "$WORK"' EXIT; else echo "# work dir: $WORK"; fi

ROOT="$WORK/root"
mkdir -p "$ROOT/scripts/lib" "$WORK/bin"
cp "$HERE/../lib/build.sh" "$ROOT/scripts/lib/build.sh"
STUB_LOG="$WORK/xcodebuild.log"
export STUB_LOG

cat >"$WORK/bin/python3" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$WORK/bin/xcodegen" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$WORK/bin/xcodebuild" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >"$STUB_LOG"
exit 64
EOF
chmod +x "$WORK/bin/"*
PATH="$WORK/bin:$PATH"
export PATH

pass=0
fail=0
OUT=''
RC=0
run_build() {
  : >"$STUB_LOG"
  OUT="$("$BASH_BIN" "$ROOT/scripts/lib/build.sh" "$1" 2>&1)"
  RC=$?
}
check() {
  if eval "$2"; then
    echo "ok $1"
    pass=$((pass + 1))
  else
    echo "not ok $1: rc=$RC; condition: $2; output: $OUT; xcodebuild: $(cat "$STUB_LOG")"
    fail=$((fail + 1))
  fi
}
has_arg() { grep -qF -- "$1" "$STUB_LOG"; }
has_no_arch_override() { ! grep -qE '(^| )ARCHS=' "$STUB_LOG"; }

run_build Release
check "Release reaches xcodebuild" '[ "$RC" -ne 0 ] && has_arg "-configuration Release"'
check "Release pins arm64 and x86_64" 'has_arg "ARCHS=arm64 x86_64"'
check "Release disables active-only architectures" 'has_arg "ONLY_ACTIVE_ARCH=NO"'
run_build Debug
check "Debug keeps the existing architecture selection" 'has_no_arch_override'

echo "# $pass passed, $fail failed"
[ "$fail" -eq 0 ]

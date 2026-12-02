#!/usr/bin/env bash
# Runs install.sh offline against fake uname, sysctl, gh and curl binaries.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

version=3.23.0
name="outskirts-${version}-macos-arm64"
mkdir -p "$tmp/release/$name" "$tmp/fake" "$tmp/gh"
printf '#!/bin/sh\necho %s\n' "$version" > "$tmp/release/$name/outskirts"
chmod +x "$tmp/release/$name/outskirts"
(cd "$tmp/release" && tar czf "$name.tar.gz" "$name" && shasum -a 256 "$name.tar.gz" > "$name.tar.gz.sha256")

cat > "$tmp/fake/uname" <<'FAKE'
#!/bin/sh
case "$1" in -s) echo Darwin ;; -m) echo "${FAKE_MACHINE:-arm64}" ;; esac
FAKE
cat > "$tmp/fake/sysctl" <<'FAKE'
#!/bin/sh
case "$2" in hw.optional.arm64) echo "${FAKE_HW_ARM64:-1}" ;; *) exit 1 ;; esac
FAKE
cat > "$tmp/fake/curl" <<'FAKE'
#!/bin/sh
echo "$*" >> "$FAKE_LOG"
out="" url=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out=$2; shift ;; https://*) url=$1 ;; esac
  shift
done
cp "$FAKE_RELEASE/${url##*/}" "$out" 2>/dev/null || { echo "curl: not found $url" >&2; exit 22; }
FAKE
cat > "$tmp/gh/gh" <<'FAKE'
#!/bin/sh
case "$1" in
  release) printf '%b' "${FAKE_RELEASES:-v3.23.0\tfalse\tfalse\n}" ;;
  attestation) [ "${FAKE_ATTESTATION:-ok}" = ok ] ;;
esac
FAKE
chmod +x "$tmp/fake/"* "$tmp/gh/gh"

# The base PATH keeps the system tools install.sh needs, but no gh.
base_path=/usr/bin:/bin:/usr/sbin:/sbin
failures=0

gh_dir="$tmp/gh"

# run <name> <expected status> <expected output pattern> [VAR=value...]
run() {
  local case_name=$1 status=$2 pattern=$3 out code=0
  shift 3
  rm -rf "$tmp/runner" && mkdir "$tmp/runner"
  out=$(env -i HOME="$HOME" PATH="$tmp/fake:$gh_dir:$base_path" RUNNER_TEMP="$tmp/runner" FAKE_RELEASE="$tmp/release" \
    FAKE_LOG="$tmp/runner/curl.log" INPUT_VERSION="$version" "$@" /bin/bash "$root/scripts/install.sh" 2>&1) || code=$?
  if [[ "$code" != "$status" ]] || ! grep -q -- "$pattern" <<< "$out"; then
    echo "FAIL $case_name (exit $code, expected $status, pattern '$pattern'):"
    echo "$out"
    failures=$((failures + 1))
  else
    echo "ok   $case_name"
  fi
}

run "attested install" 0 "Build provenance attestation verified"
run "latest resolved with gh" 0 "Installed outskirts 3.23.0" INPUT_VERSION=latest
list='v4.0.0\tfalse\tfalse\nv3.34.0\tfalse\ttrue\nv3.35.0\ttrue\tfalse\nv3.33.1\tfalse\tfalse\nv3.32.0\tfalse\tfalse\nv3.10.0\tfalse\tfalse\nv3.9.0\tfalse\tfalse\n'
run "latest is the newest 3.x release" 22 "releases/download/3.33.1/" INPUT_VERSION=latest FAKE_RELEASES="$list"
run "latest orders numerically" 22 "releases/download/3.10.0/" INPUT_VERSION=latest FAKE_RELEASES='v3.9.0\tfalse\tfalse\nv3.10.0\tfalse\tfalse\n'
run "latest without a 3.x release" 1 "::error::No outskirts 3.x release found" INPUT_VERSION=latest FAKE_RELEASES='v4.0.0\tfalse\tfalse\nv3.40.0\tfalse\ttrue\n'
run "exact version from another major" 22 "releases/download/4.0.0/" INPUT_VERSION=4.0.0
run "attestation failure" 1 "::error::Build provenance attestation" FAKE_ATTESTATION=bad
run "skipped attestation" 0 "Attestation check skipped" INPUT_VERIFY_ATTESTATION=false
run "arm64 under Rosetta" 0 "Installed outskirts 3.23.0" FAKE_MACHINE=x86_64
run "Intel machine" 1 "::error::outskirts-action needs a macOS arm64 runner" FAKE_MACHINE=x86_64 FAKE_HW_ARM64=0
run "curl restricted to HTTPS" 0 "Installed"
if [[ $(grep -c -- "--proto =https --tlsv1.2" "$tmp/runner/curl.log") != 2 ]]; then
  echo "FAIL curl is not restricted to HTTPS and TLS 1.2"; failures=$((failures + 1))
fi

gh_dir="$tmp/no-gh"
run "latest without gh" 1 "::error::The GitHub CLI (gh) is not installed.*resolve version: latest" INPUT_VERSION=latest
run "attestation without gh" 1 "::error::The GitHub CLI (gh) is not installed.*verify the build provenance"
run "no gh, attestation skipped" 0 "Installed outskirts 3.23.0" INPUT_VERIFY_ATTESTATION=false

if [[ $failures -gt 0 ]]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "all install cases passed"

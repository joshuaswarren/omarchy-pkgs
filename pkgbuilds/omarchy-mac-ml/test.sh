#!/bin/bash
# Package-local test: static checks that fail loudly on broken wiring.
set -euo pipefail
cd "$(dirname "$0")"

fail() { echo "FAIL: $1" >&2; exit 1; }

grep -q "speakerguardd" PKGBUILD || fail "PKGBUILD missing speakerguardd dependency"
grep -q "pkgrel=4" PKGBUILD || fail "pkgrel not bumped (expected 4)"
grep -q "usr/lib/omarchy-mlx" PKGBUILD || fail "PKGBUILD missing venv layout"
if grep -nE "snapshot_download|hf_download|curl|wget" PKGBUILD >/dev/null; then
  fail "model download must live in omarchy-voice-models.sh, not package()"
fi
grep -q "usr/lib/systemd/user/omarchy-voice.service" PKGBUILD || fail "unit not a user unit"
grep -q "voice-models.env" omarchy-voice || fail "entry missing env wiring"
grep -q 'VENV/bin/python' omarchy-voice || fail "entry missing venv exec"
if grep -q "'SKIP'" PKGBUILD; then fail "SKIP checksums are not allowed"; fi

python3 - <<'PY'
import hashlib, re, sys
p = open("PKGBUILD").read()
sums = re.findall(r"[0-9a-f]{64}", re.search(r"sha256sums=\(([^)]*)\)", p).group(1))
names = ["omarchy-voice", "omarchy-voice.service", "omarchy-voice-models.sh",
         "omarchy-voice-models.env", "omarchy-mac-ml.install"]
assert len(sums) == len(names) == 5, f"expected 5 sources+sums, got {len(sums)}"
for n, s in zip(names, sums):
    have = hashlib.sha256(open(n, "rb").read()).hexdigest()
    assert have == s, f"checksum mismatch for {n}"
print("checksums verified")
PY

# The downloader must write where the runtime reads: the model dir named in
# the env file (an operator-editable backup= file), not a default fixed
# before that file is read.
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir -p "$t/venv/bin"
printf '#!/bin/sh\necho "$@" > "%s/args"\n' "$t" > "$t/venv/bin/python"
chmod +x "$t/venv/bin/python"
printf 'OMARCHY_VOICE_MODEL=m/x\nOMARCHY_VOICE_REVISION=r1\nOMARCHY_VOICE_MODELS_DIR=%s/custom\n' "$t" > "$t/env"
OMARCHY_VOICE_ENV_FILE="$t/env" OMARCHY_VOICE_VENV="$t/venv" bash omarchy-voice-models.sh >/dev/null
[[ "$(cat "$t/args")" == "- m/x r1 $t/custom" ]] || fail "downloader ignored the env file model dir: $(cat "$t/args")"
[[ -d "$t/custom" ]] || fail "downloader did not create the env file model dir"

# The install hint must name a command that resolves: the downloader is not on PATH.
grep -q "run: /usr/lib/omarchy-mlx/omarchy-voice-models.sh" omarchy-mac-ml.install \
  || fail "install hint names omarchy-voice-models.sh without its installed path"

echo "omarchy-mac-ml test.sh: all checks passed"

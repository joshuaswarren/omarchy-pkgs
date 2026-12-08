#!/bin/bash
# build/build.sh's named-package plan: a dependency that lives in pkgbuilds/
# but not in the channel is pulled into the plan and ordered first, so the
# staged local repository satisfies makepkg -s. Deps the channel already
# resolves are left to pacman, and the unscoped plan is unchanged.
set -euo pipefail
BUILD_ROOT=$(realpath "${BASH_SOURCE[0]%/*}/..")
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/pkgbuilds"
cp -r "$BUILD_ROOT/helpers" "$BUILD_ROOT/build" "$TEST_ROOT/"
unset OMARCHY_RC_PINS OMARCHY_DEFER_RUNTIME_DEPS

fixture() {
  local name=$1 deps=${2:-}
  mkdir -p "$TEST_ROOT/pkgbuilds/$name/.omarchy"
  printf '{"source":"local"}\n' > "$TEST_ROOT/pkgbuilds/$name/.omarchy/package.json"
  {
    printf 'pkgname=%s\npkgver=1\npkgrel=1\n' "$name"
    printf 'arch=(x86_64)\n'
    if [[ -n "$deps" ]]; then printf 'depends=(%s)\n' "$deps"; fi
  } > "$TEST_ROOT/pkgbuilds/$name/PKGBUILD"
}

db_entry() {
  local name=$1 version=$2
  local base=${3:-$name}
  mkdir -p "$TEST_ROOT/db/$name-$version"
  printf '%%NAME%%\n%s\n\n%%BASE%%\n%s\n\n%%VERSION%%\n%s\n' "$name" "$base" "$version" > "$TEST_ROOT/db/$name-$version/desc"
}

plan() {
  local selection=$1
  rm -rf "$TEST_ROOT/plan"
  ARCH=x86_64 MIRROR=edge DRY_RUN=true PACKAGES="$selection" \
    PKGBUILDS_DIR="$TEST_ROOT/pkgbuilds" HELPERS_DIR="$TEST_ROOT/helpers" \
    FINAL_OUTPUT_DIR="$TEST_ROOT/repo" BUILD_PLAN_DIR="$TEST_ROOT/plan" \
    OMARCHY_PUBLISHED_REPO_URL="" \
    "$TEST_ROOT/build/build.sh" > "$TEST_ROOT/plan.log" 2>&1
}

# A consumer missing from the channel whose dep only exists in this tree:
# the plan builds the dep first and records the edge for build_package's
# pre-install.
fixture consumer 'dep-new dep-pub glibc'
fixture dep-new
fixture dep-pub
db_entry dep-pub 1-1
mkdir -p "$TEST_ROOT/repo"
tar --zstd -cf "$TEST_ROOT/repo/omarchy.db.tar.zst" -C "$TEST_ROOT/db" .

plan consumer
diff -u <(printf 'dep-new\nconsumer\n') "$TEST_ROOT/plan/packages"
diff -u <(printf 'consumer dep-new\n') "$TEST_ROOT/plan/dependencies"
grep -q 'dep-new - in-tree dependency of consumer missing from edge; building first' "$TEST_ROOT/plan.log"
printf 'PASS: in-tree dep missing from the channel is planned before its consumer\n'

# The dep the channel already resolves stayed out of the consumer's plan
# above; pacman -s satisfies it exactly as before this rule. A requested
# package the channel holds is still skipped, untouched by the expansion.
plan dep-pub
[[ ! -e "$TEST_ROOT/plan/packages" || ! -s "$TEST_ROOT/plan/packages" ]]
printf 'PASS: dep resolvable from the channel is not rebuilt\n'

# A dep produced by a sibling pkgname of one recipe (pkgbase != pkgname)
# maps back to its recipe directory.
fixture split-producer
sed -i 's/^pkgname=split-producer/pkgbase=split-producer\npkgname=(split-a split-b)/' \
  "$TEST_ROOT/pkgbuilds/split-producer/PKGBUILD"
fixture split-consumer 'split-b'
plan split-consumer
diff -u <(printf 'split-producer\nsplit-consumer\n') "$TEST_ROOT/plan/packages"
grep -q 'split-producer - in-tree dependency of split-consumer' "$TEST_ROOT/plan.log"
printf 'PASS: dep named by a split pkgname resolves to its recipe directory\n'

# Transitive: a pulled-in dep's own in-tree dep is planned too, ordered
# ahead of it.
fixture mid 'leaf'
fixture leaf
sed -i 's/^depends=(dep-new dep-pub glibc)/depends=(mid dep-pub)/' \
  "$TEST_ROOT/pkgbuilds/consumer/PKGBUILD"
plan consumer
diff -u <(printf 'leaf\nmid\nconsumer\n') "$TEST_ROOT/plan/packages"
diff -u <(printf 'consumer mid\nmid leaf\n') "$TEST_ROOT/plan/dependencies"
printf 'PASS: in-tree dep expansion is transitive and ordered\n'

# The unscoped plan collects every recipe needing updates without the
# named-package expansion; behaviour there is unchanged.
rm -rf "$TEST_ROOT/plan"
ARCH=x86_64 MIRROR=edge DRY_RUN=true PACKAGES='' \
  PKGBUILDS_DIR="$TEST_ROOT/pkgbuilds" HELPERS_DIR="$TEST_ROOT/helpers" \
  FINAL_OUTPUT_DIR="$TEST_ROOT/repo" BUILD_PLAN_DIR="$TEST_ROOT/plan" \
  OMARCHY_PUBLISHED_REPO_URL="" \
  "$TEST_ROOT/build/build.sh" > "$TEST_ROOT/plan.log" 2>&1
diff -u <(printf 'consumer\ndep-new\nleaf\nmid\nsplit-consumer\nsplit-producer\n' | sort) \
  <(sort "$TEST_ROOT/plan/packages")
printf 'PASS: unscoped plan unchanged\n'

# A split recipe only partially published to the channel is a hard error,
# not a skippable dep: split-a sits in the db at 1-1 while its sibling
# split-b is absent. The plan propagates check_needs_build's error instead
# of writing a consumer-only plan that fails on target not found.
db_entry split-a 1-1 split-producer
tar --zstd -cf "$TEST_ROOT/repo/omarchy.db.tar.zst" -C "$TEST_ROOT/db" .
if plan split-consumer; then
  echo 'FAIL: partially published in-tree dep did not stop the plan' >&2
  exit 1
fi
grep -q 'split-producer 1-1 is partially published (missing: split-b)' "$TEST_ROOT/plan.log"
[[ ! -e "$TEST_ROOT/plan/packages" ]]
printf 'PASS: partially published in-tree dep fails the plan\n'

# Same channel, recipe bumped to 1-2: the published split-a edge must not
# mark the recipe seen, or the unpublished split-b edge is never evaluated
# and the plan silently drops to the consumer alone. Both depends orders
# pull the recipe in.
sed -i 's/^pkgrel=1/pkgrel=2/' "$TEST_ROOT/pkgbuilds/split-producer/PKGBUILD"
fixture split-consumer-ab 'split-a split-b'
fixture split-consumer-ba 'split-b split-a'
plan split-consumer-ab
diff -u <(printf 'split-producer\nsplit-consumer-ab\n') "$TEST_ROOT/plan/packages"
plan split-consumer-ba
diff -u <(printf 'split-producer\nsplit-consumer-ba\n') "$TEST_ROOT/plan/packages"
printf 'PASS: a published sibling pkgname does not mark its recipe seen\n'

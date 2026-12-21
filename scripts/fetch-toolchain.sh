#!/usr/bin/env bash
# Clone the pinned Rattle toolchain and point this repo's MODULE.bazel at it.
#
# The toolchain's Bazel module root is the `rattle/` subdirectory of
# github.com/anthropics/rattle; Bazel cannot resolve a module from a
# subdirectory of a git repo, so we pin a local checkout instead.
#
# The public toolchain repo does not ship a prebuilt compiler: if the
# checkout has no rattle/build/rattle, run its bootstrap.sh yourself
# (4-6 hours on 12 cores; see the toolchain README) or drop a
# pre-bootstrapped build/rattle in place before building this repo.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${RATTLE_DIR:-$ROOT/.toolchain/rattle}"
COMMIT=3237c1496bb7566637d2bacf51c67d8c984d4e56
REPO=https://github.com/anthropics/rattle.git

# The module root is either the checkout itself or its rattle/ subdirectory.
if [ -f "$DEST/rattle/MODULE.bazel" ]; then
    MODULE_DIR="$DEST/rattle"
elif [ -f "$DEST/MODULE.bazel" ]; then
    MODULE_DIR="$DEST"
else
    if [ -d "$DEST" ]; then
        echo "error: no MODULE.bazel found in $DEST or $DEST/rattle" >&2
        exit 1
    fi
    echo "cloning $REPO into $DEST"
    git clone "$REPO" "$DEST"
    git -C "$DEST" checkout --detach "$COMMIT"
    if [ -f "$DEST/rattle/MODULE.bazel" ]; then
        MODULE_DIR="$DEST/rattle"
    else
        MODULE_DIR="$DEST"
    fi
fi

if [ ! -x "$MODULE_DIR/build/rattle" ]; then
    echo "warning: $MODULE_DIR/build/rattle is missing." >&2
    echo "The toolchain must be bootstrapped before this repo can build." >&2
    echo "Run ./bootstrap.sh inside $MODULE_DIR (takes hours), or place a" >&2
    echo "pre-bootstrapped build/rattle there." >&2
fi

MODULE="$ROOT/MODULE.bazel"
BEGIN="# --- toolchain override (managed by scripts/fetch-toolchain.sh) ---"
END="# --- end toolchain override ---"
STANZA="$(printf '%s\nlocal_path_override(\n    module_name = "rattle",\n    path = "%s",\n)\n%s' "$BEGIN" "$MODULE_DIR" "$END")"

python3 - "$MODULE" "$STANZA" <<'PY'
import sys, re
path, stanza = sys.argv[1], sys.argv[2]
src = open(path).read()
begin = "# --- toolchain override (managed by scripts/fetch-toolchain.sh) ---"
end = "# --- end toolchain override ---"
pattern = re.compile(re.escape(begin) + r".*?" + re.escape(end), re.S)
if pattern.search(src):
    src = pattern.sub(stanza, src)
else:
    src = src.replace(begin, stanza)
open(path, "w").write(src)
PY
echo "toolchain pinned at $COMMIT; MODULE.bazel now resolves @rattle from $MODULE_DIR"

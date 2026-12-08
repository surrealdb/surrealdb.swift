#!/usr/bin/env bash
# Checks out surrealdb-protocol at the pinned release into .build/surrealdb-protocol,
# for the conformance vector tests and the conformance driver. The vectors and
# scenarios stay in that repository; nothing from it is committed here.
set -euo pipefail

# The commit of release v0.14.0: a commit can't be moved the way a tag can.
# Bump with ConformanceVectors.pinnedVersion and .github/workflows/ci.yml.
commit="${SURREALDB_PROTOCOL_COMMIT:-46cef3eeab5922b526440f7d89c7ef47e6621518}"
root="$(cd "$(dirname "$0")/.." && pwd)"
dest="${SURREALDB_PROTOCOL_DIR:-$root/.build/surrealdb-protocol}"

if [ ! -d "$dest/.git" ]; then
    mkdir -p "$dest"
    git -C "$dest" init --quiet
    git -C "$dest" remote add origin https://github.com/surrealdb/surrealdb-protocol.git
fi
git -C "$dest" fetch --quiet --depth 1 origin "$commit"
git -C "$dest" -c advice.detachedHead=false checkout --quiet "$commit"
echo "surrealdb-protocol $commit at $dest"

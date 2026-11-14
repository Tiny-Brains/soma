#!/usr/bin/env bash
# The offline regression suite: every *.case.json under tests/, run by `orion-server test` with the
# set's shared definitions. The set carries the two plugins this package ships (plugins/*/plugin.toml
# and their components), so tb.rating and tb.pairing run for real; naming them again with
# --plugin-dir declares each twice and is refused. No database, no stack: a case's connector calls are answered by its stubs, one value
# per connector, so a case shapes one row that satisfies every read on its branch. Since Orion
# 1.10.0 a case runs at a node's cost (no trace, no capture), so a clock's loop is affordable.
#
#   ./scripts/check-tests.sh
#
# RUNNER_TOKEN_SECRET is what the token route's jwt_sign reads (env://); a stand-in is enough
# offline, as check-defs.sh supplies stand-ins for the config's required variables.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v orion-server > /dev/null || { echo "orion-server is not on PATH" >&2; exit 1; }
export RUNNER_TOKEN_SECRET="${RUNNER_TOKEN_SECRET:-check-tests-not-a-secret-but-thirty-two-bytes-long}"
orion-server test tests --definitions .

# tests/with-ants/ names cartridge functions, and the set carries none (the node image takes them
# from their releases), so those cases need the plugins' directories: TB_ANTS_PLUGIN_DIR and
# TB_SLAM_PLUGIN_DIR, else the kalam checkout's copies beside this one, else the checkout dists.
# `test` does not recurse, so the main run above never sees them. Both are required now: the map
# upload names both engines, and a run with only one plugin cannot resolve the other function.
args=()
found=0
for pair in "ANTS:../kalam/plugins/tb-ants:../ants/dist" "SLAM:../kalam/plugins/tb-slam:../slam/dist"; do
  name=${pair%%:*}; rest=${pair#*:}; first=${rest%%:*}; second=${rest#*:}
  eval "override=\${TB_${name}_PLUGIN_DIR:-}"
  d=""
  for candidate in "$override" "$first" "$second"; do
    if [ -n "$candidate" ] && [ -f "$candidate/plugin.toml" ]; then d="$candidate"; break; fi
  done
  [ -n "$d" ] || { echo "note: tests/with-ants skipped -- no ${name} plugin directory" >&2; exit 0; }
  args+=(--plugin-dir "$d")
done
orion-server test tests/with-ants --definitions . "${args[@]}"

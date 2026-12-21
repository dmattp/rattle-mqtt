#!/usr/bin/env bash
# One-command rerun: full integration suite against a dedicated mosquitto broker.
set -euo pipefail
cd "$(dirname "$0")"
./test.sh
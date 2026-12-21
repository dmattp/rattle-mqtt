#!/usr/bin/env bash
# One-command rerun: codec unit suite for the Rattle MQTT library.
set -euo pipefail
cd "$(dirname "$0")"
bazel run //tests/codec:codec_tests
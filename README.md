# rattle-mqtt — a pure-Rattle MQTT 3.1.1 client library

A reusable MQTT 3.1.1 client written entirely in Rattle (no C bindings, no
sidecars in the runtime path — standard library and native TCP sockets only),
with integration-tested interoperability against Mosquitto.

Licensed under Apache-2.0. Copyright 2026 Matt Placek.

## Layout

- `library/mqtt/` — the client library (`src/lib.rt`)
- `examples/publisher/`, `examples/subscriber/` — tiny example apps
- `tests/codec/` — codec unit suite (wire vectors, byte-boundary splits,
  remaining-length bounds, fake-peer harness)
- `tests/dbgconn/` — small connection-debug helper binary
- `test.sh` — one-command integration suite (spawns its own broker)
- `rerun-codec.sh`, `rerun-test.sh` — one-command reruns of the two suites
- `scripts/fetch-toolchain.sh` — pins and fetches the Rattle toolchain
- `rat.toml` (+ per-package `rat.toml`, `rat.lock`) — [rat](https://github.com/querygraph/rat)
  workspace manifests for the den packaging; the Bazel build remains primary
- `tests/integration/runs/` — per-run logs and failing fixtures (gitignored)

## Reproducible build

The build is pinned and deterministic:

- `.bazelversion` pins Bazel (bazelisk; tested with Bazel 9.4.0).
- `MODULE.bazel` pins the Rattle toolchain to
  `anthropics/rattle` commit `3237c1496bb7566637d2bacf51c67d8c984d4e56`
  ("Initial release"). Bazel cannot resolve a Bazel module from a
  subdirectory of a git repo, so the toolchain is consumed from a local
  checkout at that commit.

Setup:

```bash
./scripts/fetch-toolchain.sh   # clones the pinned toolchain into .toolchain/
                               # and points MODULE.bazel at it
```

**Toolchain bootstrap prerequisite:** the public toolchain repository does
not ship a prebuilt compiler, and its Bazel module requires one
(`rattle/build/rattle`). Either place a pre-bootstrapped `build/rattle` in
the toolchain checkout, or run its `bootstrap.sh` — a from-source bootstrap
takes hours (4–6 h on 12 cores per the toolchain README). Host requirements
follow the toolchain: x86-64 Linux with AVX2.

Build:

```bash
bazel build //library/mqtt:mqtt          # the library
bazel build //examples/...               # the example apps
bazel run  //tests/codec:codec_tests     # codec unit suite
```

The repository is also a [rat](https://github.com/querygraph/rat) workspace
(see the `rat.toml` files). With rat 0.3.0 and Docker, `rat prove` checks the
theorems of all five packages against Rattle
`3237c1496bb7566637d2bacf51c67d8c984d4e56` — the same pin the Bazel build
uses — and all five pass. The Bazel example and debug-helper targets remain
`proved = False` (unchanged): Bazel's proved builds also demand a
whole-program verdict, which those IO programs do not carry, while `rat
prove` checks theorems only.

## Install as a package

The library is published as the `mqtt` package (v0.1.0) as a release archive.
A listing in the Open Rattle package index has been proposed
([openrattleorg/crates-index#3](https://github.com/openrattleorg/crates-index/pull/3))
but is not merged yet, so install from the archive URL:

```bash
cargo rattle add https://github.com/dmattp/rattle-mqtt/releases/download/v0.1.0/mqtt-0.1.0.zip
```

That writes the `{version, url, sha256}` entry into your `Rattle.json` (the
lock file; the build checks the hash at fetch time). Then wire the package
into `MODULE.bazel` and depend on its crate `@mqtt//mqtt`:

```python
crates = use_extension("@rattle//bazel:crates.bzl", "crates")
crates.from_file(file = "//:Rattle.json")
use_repo(crates, "mqtt")

rattle_binary(
    name = "program",
    deps = ["@mqtt//mqtt", "@rattle//library/std"],
)
```

The package contains `src/lib.rt` and `Rattle.json` only — no build files,
no local paths, no secrets.

As a Bazel module, the library is also published as `rattle_mqtt` (version
`0.2.1`, matching the `v0.2.1` tag). Once a registry lists it, a consumer can
depend on it by name; until then, use a `local_path_override` or
`archive_override` of this repository and resolve the Rattle toolchain in the
root module (overrides in dependencies are not applied):

```python
# MODULE.bazel
bazel_dep(name = "rattle_mqtt")
bazel_dep(name = "rattle")
local_path_override(module_name = "rattle_mqtt", path = "/path/to/rattle-mqtt")
local_path_override(module_name = "rattle", path = "/path/to/rattle/rattle")
```

```python
# BUILD.bazel
load("@rattle//bazel:rules.bzl", "rattle_binary")

rattle_binary(
    name = "program",
    deps = ["@rattle_mqtt//library/mqtt:mqtt", "@rattle//library/std"],
)
```

## Integration tests

`./test.sh` (or `./rerun-test.sh`) builds the library and examples, starts a
**dedicated** mosquitto broker on a temporary high port with an isolated
config, fresh topic prefix, and its own `HOME` — it never touches a
pre-existing or system broker — runs the acceptance cases with the Rattle
examples against it, and exits nonzero on any failure. Per-run logs and
fixtures are kept under `tests/integration/runs/<ts>-<pid>/` (gitignored).

Requirements: `mosquitto` and `mosquitto-clients` (tested with 2.0.18).

## Import and use

```rust
#![dialect(Rust)]

use std::time::Duration;
use mqtt::{MqttClient, Poll};

let mut client = MqttClient::new();
// clean_session = true is required; persistent sessions are rejected.
client.connect("127.0.0.1", 1883, "demo-client", 30, true,
               Duration::from_secs(10))?;
client.subscribe("sensors/+", 0)?;
client.publish("sensors/temp", b"21.5", false)?;

loop {
    match client.poll(Duration::from_millis(250))? {
        Poll::Message => {
            if let Some(msg) = client.take_message() {
                // msg.topic: Vec<u8>, msg.payload: Vec<u8>,
                // msg.retain: bool, msg.qos: u8
            }
        }
        Poll::Idle => {}          // keepalive is serviced automatically
        Poll::PingResp => {}      // informational
    }
}
client.disconnect()?;
```

## Supported features (tested)

MQTT 3.1.1 over native TCP, clean session only:

- CONNECT / CONNACK (with session-present handling), CONNECT failure codes
- PUBLISH QoS 0 and QoS 1 (retain flag both directions), SUBSCRIBE / SUBACK
  (QoS 0 or 1 granted), UNSUBSCRIBE / UNSUBACK, PINGREQ / PINGRESP keepalive,
  DISCONNECT on graceful close
- QoS 1 end-to-end: outbound `publish_qos1` + `await_ack` (PUBACK matching;
  duplicate/stale PUBACKs tolerated; wrong-kind rejected), bounded in-flight
  window (16; `Unsupported` when full), inbound PUBLISH answered with a
  matching PUBACK before queue-bound admission, DUP-flagged redeliveries
  delivered as received (at-least-once). The examples accept `--qos 0|1` and
  reject QoS > 1 client-side; nothing is silently downgraded.
- Topic/filter validation (`+`, `#`, `$`-topic rules), bounded remaining-length
  decoding (rejects > 4-byte and over-cap lengths)
- Bounded inbound queue: at most 256 buffered messages
  (`MAX_INBOUND_MESSAGES`); a message that does not fit is dropped, counted
  (`inbound_dropped`), and reported as `InboundOverflow`. Dropped messages
  are never PUBACKed, but that does not bring them back: this client always
  requests a clean session, and a broker resends unacknowledged messages
  only when the client reconnects with its old session (MQTT 3.1.1 §4.4).
  A message dropped at the limit is therefore **lost**; `InboundOverflow`
  and `inbound_dropped()` are how a program detects it. The drop can only
  occur while `await_ack` is waiting, because `poll` hands over queued
  messages before it reads more.

## Verification status: tested vs. formally verified

This library uses `#![dialect(Rust)]`. Under this dialect Rattle proves the
code is memory-safe, while arithmetic overflow and out-of-bounds indexing
can still cause panics. MQTT protocol correctness has not been formally
verified: the library ships **no proofs and no contracts** (no
`requires`/`ensures`, no AnTT proofs), so every functional claim above
rests on testing alone, across two test suites:

1. **Codec unit suite** (`bazel run //tests/codec:codec_tests`) — fixed wire
   vectors, byte-at-a-time feeding, length-boundary tests, and a fake-peer
   harness covering truncated frames, bad flags, oversized lengths, refused
   CONNACK, mismatched acks, PUBLISH-before-SUBACK, missing PINGRESP, and
   QoS 1 flows. Current status: **143/143 pass**.
2. **Integration suite** (`./test.sh`) against Mosquitto 2.0.18 — current
   status: **10/10 pass**:
   - native publish (binary-safe, byte-exact vs. fixtures; empty payload)
   - native subscribe (raw bytes + topic; empty payload)
   - streaming: empty / NUL+0xff / UTF-8 / 64 KiB payloads, burst
     order + count, both directions
   - filters + unsubscribe: `+`/`#` positive/negative, UNSUBACK-gated
   - retained delivery + clearing
   - idle keepalive (PINGREQ/PINGRESP observed in the broker log)
   - recovery: broker stop → bounded error → restart → reconnect +
     resubscribe → message; DISCONNECT verified on graceful close
   - QoS 1 in both directions with PUBACK matching asserted from the
     broker log; QoS 2 rejected

## Known limitations

- **QoS 2, TLS, MQTT 5, will messages, credentials**: not supported;
  rejected explicitly (`clean_session = false` and unsupported features
  return `MqttError::Unsupported`; `--qos 2` is rejected client-side).
- **Broker-driven QoS 1 redelivery**: at-least-once semantics are covered at
  the codec level (DUP-flagged PUBLISH re-ACKed and delivered as received);
  inducing a real broker redelivery would require a faulty client and was
  not done in integration tests.
- Single-threaded, blocking-socket client; no automatic reconnect (callers
  reconnect explicitly — that is what the recovery case exercises).
- No formal verification (see above).

## Provenance

Library and tests were authored by a local Qwen4 model
(Qwen4-35B-A3B served by vLLM) across four harness exercises, under
watchdog-style oversight with no cloud-model assistance: a "can a local
model ship useful Rattle code?" build campaign, dispatched 2026-12-20.
Oversighter interventions (diagnoses handed to the model, not fixes) are
part of the campaign record. Copyright is Matt Placek's; license Apache-2.0.

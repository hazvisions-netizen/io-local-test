#!/usr/bin/env bash
# Is it still as quick and as small as it was? Run before each merge that touches the firmware:
#
#   io-local/tools/speed_gate.sh           compare with speed_baseline.json; fails if something got worse
#   io-local/tools/speed_gate.sh --raise   save what is measured now as the new baseline, to be committed
#                                          with the reason
#
# Offline, writes only under firmware/target/speed (or SPEED_TARGET) and, with --raise, the baseline.
# It never talks to the glasses. How the pages are measured is told in the benchmark:
# io-local/firmware/crates/io-local-desktop-sim/tests/speed.rs
set -euo pipefail
raise=
case "${1:-}" in "") ;; --raise) raise=1 ;; *) echo "usage: $0 [--raise]" >&2; exit 2 ;; esac
tools="$(cd "$(dirname "$0")" && pwd)"
cd "$tools/../firmware"
target="${SPEED_TARGET:-$PWD/target/speed}"
mkdir -p "$target"
export IO_LOCAL_TEST_FONT="${IO_LOCAL_TEST_FONT:-/usr/share/fonts/noto/NotoSans-Regular.ttf}"

# As build-candidate.sh builds what is sent to the glasses, but for the build's own name.
paths=("$(rustc --print sysroot)/lib/rustlib/src/rust=" "crates=" "crates/apps=")
for folder in "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/; do paths+=("${folder%/}="); done
short="$(printf "'--remap-path-prefix=%s'," "${paths[@]}")"
IO_LOCAL_LOG_ID=abcdef IO_LOCAL_OS_VERSION="io-local 260101.0000" IO_LOCAL_LINKER_SCRIPT=link-mux-10822.ld IO_LOCAL_BT_RADIO_EXTERNAL=1 \
  cargo build -q --offline --locked --release -p io-local-firmware --features log-codes --target thumbv8m.main-none-eabihf \
  --target-dir "$target" --config "target.'thumbv8m.main-none-eabihf'.rustflags=[$short]"

cargo test -q --offline --locked --release --target x86_64-unknown-linux-gnu --target-dir "$target" \
  -p io-local-desktop-sim --test speed -- --ignored --nocapture > "$target/speed.txt" || { cat "$target/speed.txt"; exit 1; }

python3 -I "$tools/speed_gate.py" "$target/thumbv8m.main-none-eabihf/release/io-local-firmware" \
  "$target/speed.txt" "$tools/speed_baseline.json" ${raise:+--raise}

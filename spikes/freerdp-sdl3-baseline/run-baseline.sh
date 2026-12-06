#!/bin/zsh
set -euo pipefail

# Phase 0 live test runner for clean upstream FreeRDP 3.33.1 sdl-freerdp.
# Does not store or echo credentials; pass /u:... /p:... or a .rdp file via extra args.

repo="$(cd -- "$(dirname -- "$0")/../.." && pwd)"
arch="$(uname -m)"
bin="$repo/.build/$arch/build/freerdp-client-sdl3-spike/client/SDL/SDL3/sdl-freerdp"

if [[ ! -x "$bin" ]]; then
  echo "Baseline binary missing: $bin" >&2
  echo "Run: spikes/freerdp-sdl3-baseline/build.sh --sdl3-only" >&2
  exit 2
fi

usage() {
  cat <<'EOF'
Usage:
  spikes/freerdp-sdl3-baseline/run-baseline.sh <preset> [sdl-freerdp args...]

Presets:
  tcp-avc444      AVC444v2 + TCP only (/multitransport:tcp-only) + dynamic-resolution + clipboard + mac audio
  udp-avc444      AVC444v2 + RDPEUDP (/multitransport:udp) + dynamic-resolution + clipboard + mac audio
  udp-preferred   AVC444v2 + RDPEUDP static+DVC (/multitransport:udp-preferred)
  game-relative   udp-avc444 + relative mouse & keyboard/mouse grab (/mouse:relative:on,grab:on +grab-keyboard)
  rdp-file        Pass a .rdp file directly without overriding codec/transport flags

Examples:
  ./run-baseline.sh tcp-avc444 /v:198.51.100.50 /u:alice
  ./run-baseline.sh udp-avc444 /v:198.51.100.50 /u:alice
  ./run-baseline.sh game-relative /v:198.51.100.50 /u:alice /f
  ./run-baseline.sh rdp-file /path/to/session.rdp

Debug logging:
  Set MACREMOTE_SPIKE_LOG=1 to record codec/multitransport negotiation logs under .build/logs/.
EOF
}

if [[ $# -lt 1 || "$1" == "-h" || "$1" == "--help" ]]; then
  usage
  exit 0
fi

preset="$1"
shift

common_args=(
  +dynamic-resolution
  /clipboard
  /sound:sys:mac
)

case "$preset" in
  tcp-avc444)
    preset_args=(/gfx:avc444:on /multitransport:tcp-only "${common_args[@]}")
    ;;
  udp-avc444)
    preset_args=(/gfx:avc444:on /multitransport:udp "${common_args[@]}")
    ;;
  udp-preferred)
    preset_args=(/gfx:avc444:on /multitransport:udp-preferred "${common_args[@]}")
    ;;
  game-relative)
    preset_args=(
      /gfx:avc444:on
      /multitransport:udp
      /mouse:relative:on,grab:on
      +grab-keyboard
      "${common_args[@]}"
    )
    ;;
  rdp-file)
    preset_args=()
    ;;
  *)
    echo "Unknown preset: $preset" >&2
    usage >&2
    exit 2
    ;;
esac

if [[ "${MACREMOTE_SPIKE_LOG:-0}" == "1" ]]; then
  mkdir -p "$repo/.build/logs"
  log_file="$repo/.build/logs/sdl3-baseline-${preset}-$(date -u +%Y%m%dT%H%M%SZ).log"
  export WLOG_FILTER="com.freerdp.core.multitransport:DEBUG,com.freerdp.core.rdpeudp:DEBUG,com.freerdp.channels.drdynvc.client:DEBUG,com.freerdp.channels.rdpgfx.client:DEBUG,com.freerdp.codec:DEBUG"
  echo "Logging negotiation diagnostics to: $log_file"
  exec "$bin" "${preset_args[@]}" "$@" 2>&1 | tee "$log_file"
else
  exec "$bin" "${preset_args[@]}" "$@"
fi

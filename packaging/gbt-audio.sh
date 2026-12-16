#!/bin/sh
# Hub audio path: UDP receiver -> PipeWire playback to the BlueZ speaker sink only.
# Never changes or targets the default output. Prints no device address.
set -u
status="${GBT_LINK_STATUS:-$HOME/.config/goluboytooth/link-status}"
port="${GBT_PORT:-47990}"
bin="${GBT_NETAUDIO:-$HOME/.local/bin/netaudio}"
devices="${GBT_DEVICES:-$HOME/.config/goluboytooth/devices.json}"
# The bonded speaker's address, normalized to lowercase hex without separators, so only its
# bluez_output sink is used. Never printed: device addresses stay out of logs.
want=$(tr -d '\n' < "$devices" 2>/dev/null |
  sed -n 's/.*"address"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
  tr 'A-F' 'a-f' | tr -d ':-_')
while :; do
  sink=""
  if [ -n "$want" ]; then
    sink=$(pactl list short sinks 2>/dev/null |
      while read -r _ name _; do
        addr=$(printf '%s' "$name" | sed -n 's/^bluez_output\.//p' |
          tr 'A-F' 'a-f' | tr -d ':_-')
        case "$addr" in
          "$want"|"$want".*)
            printf '%s\n' "$name"
            break
            ;;
        esac
      done)
  fi
  if [ -z "$sink" ]; then
    sleep 2
    continue
  fi
  echo "audio: speaker sink found"
  "$bin" receive 0.0.0.0 "$port" "$status" |
    pw-play --target="$sink" --rate 48000 --channels 2 --format s16 - 2>/dev/null
  echo "audio: playback stopped; retrying"
  sleep 2
done

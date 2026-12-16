#!/bin/sh
# Hub audio path: UDP receiver -> PipeWire playback to the BlueZ speaker sink only.
# Never changes or targets the default output. Prints no device address.
set -u
status="${GBT_LINK_STATUS:-$HOME/.config/goluboytooth/link-status}"
port="${GBT_PORT:-47990}"
bin="${GBT_NETAUDIO:-$HOME/.local/bin/netaudio}"
while :; do
  sink=$(pactl list short sinks 2>/dev/null |
    awk '$2 ~ /^bluez_output\./ && $2 !~ /\.monitor$/ {print $2; exit}')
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

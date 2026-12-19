#!/bin/sh
# Hub audio path: UDP receiver -> PipeWire playback to the BlueZ speaker sink only.
# Never changes or targets the default output. Prints no device address.
set -u
status="${GBT_LINK_STATUS:-$HOME/.config/goluboytooth/link-status}"
port="${GBT_PORT:-47990}"
bin="${GBT_NETAUDIO:-$HOME/.local/bin/netaudio}"
volfile="${GBT_VOLUME_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/goluboytooth/volume}"
verify="${GBT_VERIFY_INTERVAL:-1}"
# A malformed, non-positive or sub-0.1 interval makes sleep return at once (or nearly
# at once), which turns the monitor loop into a fork loop; use one second instead.
case "$verify" in
  ''|.*|*.|*.*.*|*[!0-9.]*) verify=1 ;;
  *.*)
    int=${verify%%.*}
    frac=${verify#*.}
    case "$int" in *[1-9]*) ;; *)
      case "$frac" in [1-9]*) ;; *) verify=1 ;; esac ;;
    esac ;;
  *)
    case "$verify" in *[1-9]*) ;; *) verify=1 ;; esac ;;
esac
devices="${GBT_DEVICES:-$HOME/.config/goluboytooth/devices.json}"
# The bonded speaker's address, normalized to lowercase hex without separators, so only its
# bluez_output sink is used. Never printed: device addresses stay out of logs.
want=$(tr -d '\n' < "$devices" 2>/dev/null |
  sed -n 's/.*"address"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
  tr 'A-F' 'a-f' | tr -d ':-_')
# Print the speaker sink's index and name, space separated, or nothing when it is absent.
speaker_sink() {
  pactl list short sinks 2>/dev/null |
    while read -r id name _; do
      addr=$(printf '%s' "$name" | sed -n 's/^bluez_output\.//p' |
        tr 'A-F' 'a-f' | tr -d ':_-')
      case "$addr" in
        "$want"|"$want".*)
          printf '%s %s\n' "$id" "$name"
          break
          ;;
      esac
    done
}

# Desired volume in percent from the persisted control file; 60 when missing or malformed.
# netaudio volume [0..100] reads and atomically replaces the same file.
read_volume() {
  v=""
  [ -r "$volfile" ] && v=$(cat "$volfile" 2>/dev/null)
  # Trim surrounding whitespace; internal whitespace makes the file malformed.
  while :; do
    case "$v" in
      [[:space:]]*) v=${v#?} ;;
      *[[:space:]]) v=${v%?} ;;
      *) break ;;
    esac
  done
  case "$v" in
    0|[1-9]|[1-9][0-9]|100) ;;
    *) v=60 ;;
  esac
  printf '%s\n' "$v"
}

# Print the front-left volume of the given sink as a percentage (e.g. 35%), or nothing.
sink_volume() {
  pactl get-sink-volume "$1" 2>/dev/null |
    sed -n 's/.*front-left: *[0-9]* *\/ *\([0-9]*%\).*/\1/p'
}

# Print the sink id currently carrying the given sink-input, or nothing when it is gone.
input_sink() {
  pactl list short sink-inputs 2>/dev/null |
    awk -v id="$1" '$1 == id { print $2; exit }'
}

# Bring the current speaker sink to the persisted desired volume. Read back after setting:
# record it as applied only when the sink matches, so a failed set or a fresh reconnect is
# retried on the next verify pass instead of being silently accepted.
sync_volume() {
  wantvol=$(read_volume)
  vol=$(sink_volume "$sink")
  if [ "$sink_id" = "$applied_sink_id" ] && [ "$vol" = "${wantvol}%" ] &&
    [ "$applied_volume" = "$wantvol" ]; then
    return 0
  fi
  pactl set-sink-volume "$sink" "${wantvol}%" 2>/dev/null || true
  vol=$(sink_volume "$sink")
  echo "audio: volume changed; volume ${vol:-UNKNOWN}"
  if [ "$vol" = "${wantvol}%" ]; then
    applied_sink_id=$sink_id
    applied_volume=$wantvol
  else
    applied_sink_id=""
    applied_volume=""
  fi
}

# pw-play silently falls back to the default sink when its --target does not resolve yet
# (verified with an unknown target: the stream landed on the default sink with no error).
# Check the new sink-input after each start, move it to the speaker if it landed elsewhere,
# and restart the pipeline if it cannot be put on the speaker sink. Keep checking while it
# plays: a profile switch or reconnect can move the live stream to the default sink, or make
# the speaker sink vanish and return under a new id, without pw-play exiting.
applied_sink_id=""
applied_volume=""
while :; do
  sink=""
  sink_id=""
  if [ -n "$want" ]; then
    line=$(speaker_sink)
    if [ -n "$line" ]; then
      sink_id=${line%% *}
      sink=${line#* }
    fi
  fi
  if [ -z "$sink" ]; then
    sleep 2
    continue
  fi
  wantvol=$(read_volume)
  pactl set-sink-volume "$sink" "${wantvol}%" 2>/dev/null || true
  vol=$(sink_volume "$sink")
  echo "audio: speaker sink found; volume ${vol:-UNKNOWN}"
  applied_sink_id=""
  applied_volume=""
  if [ "$vol" = "${wantvol}%" ]; then
    applied_sink_id=$sink_id
    applied_volume=$wantvol
  fi
  before=$(pactl list short sink-inputs 2>/dev/null | awk '{printf "%s ", $1}')
  "$bin" receive 0.0.0.0 "$port" "$status" |
    pw-play --target="$sink" --rate 48000 --channels 2 --format s16 - 2>/dev/null &
  play_pid=$!
  input=""
  tries=0
  while [ "$tries" -lt 15 ]; do
    sleep 0.2
    input=$(pactl list short sink-inputs 2>/dev/null | awk -v before="$before" '
      BEGIN { n = split(before, ids, " "); for (i = 1; i <= n; i++) if (ids[i] != "") seen[ids[i]] = 1 }
      !($1 in seen) { print $1; exit }')
    if [ -n "$input" ]; then
      break
    fi
    kill -0 "$play_pid" 2>/dev/null || break
    tries=$((tries + 1))
  done
  linked=0
  if [ -n "$input" ]; then
    on=$(input_sink "$input")
    if [ "$on" != "$sink_id" ]; then
      echo "audio: stream landed on another sink; moving it to the speaker"
      pactl move-sink-input "$input" "$sink_id" 2>/dev/null || true
      on=$(input_sink "$input")
    fi
    if [ "$on" = "$sink_id" ]; then
      echo "audio: stream linked to the speaker sink"
      linked=1
    else
      echo "audio: stream not on the speaker sink; restarting"
    fi
  else
    echo "audio: stream did not appear; restarting"
  fi
  if [ "$linked" = 1 ]; then
    state=linked
    while kill -0 "$play_pid" 2>/dev/null; do
      sleep "$verify"
      kill -0 "$play_pid" 2>/dev/null || break
      line=$(speaker_sink)
      if [ -n "$line" ]; then
        sink_id=${line%% *}
        sink=${line#* }
      else
        sink_id=""
        sink=""
      fi
      on=$(input_sink "$input")
      if [ -z "$on" ]; then
        echo "audio: stream sink-input vanished; restarting"
        break
      fi
      if [ -z "$sink" ]; then
        if [ "$state" != lost ]; then
          echo "audio: speaker sink lost; waiting for it to return"
          state=lost
        fi
        applied_sink_id=""
        applied_volume=""
        continue
      fi
      if [ "$on" = "$sink_id" ]; then
        sync_volume
        if [ "$state" != linked ]; then
          echo "audio: stream linked to the speaker sink"
          state=linked
        fi
        continue
      fi
      echo "audio: stream left the speaker sink; moving it back"
      pactl move-sink-input "$input" "$sink_id" 2>/dev/null || true
      on=$(input_sink "$input")
      if [ "$on" = "$sink_id" ]; then
        sync_volume
        echo "audio: stream linked to the speaker sink"
        state=linked
      else
        echo "audio: stream not on the speaker sink; restarting"
        break
      fi
    done
  fi
  kill "$play_pid" 2>/dev/null || true
  wait "$play_pid" 2>/dev/null || true
  echo "audio: playback stopped; retrying"
  sleep 2
done

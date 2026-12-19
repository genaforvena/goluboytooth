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
streamfile="${GBT_STREAM_STATUS:-$HOME/.config/goluboytooth/stream-status}"
stream_tmp="${streamfile}.tmp.$$"
errfile="${TMPDIR:-/tmp}/gbt-audio-err.$$"
capturefifo="${GBT_CAPTURE_FIFO:-${XDG_CONFIG_HOME:-$HOME/.config}/goluboytooth/capture.fifo}"
capture_profile="${GBT_CAPTURE_PROFILE:-headset-head-unit-msbc}"
playback_profile="${GBT_PLAYBACK_PROFILE:-a2dp-sink}"
capreq="${streamfile}.capture.$$"
captl="${streamfile}.capture-ctl.$$"
capexit="${streamfile}.capture-exit.$$"
caperr="${TMPDIR:-/tmp}/gbt-capture-err.$$"
capture_target=""
capture_target_ok=0
cap_waiter=""
cap_pid=""
cap_src_id=""
cap_just_started=0
switched_profile=0
st_capture_device=""
st_capture_flowing=0
st_capture_error=""
card=""
mkdir -p "$(dirname "$streamfile")" 2>/dev/null || true
cleanup() {
  [ -n "$cap_pid" ] && kill "$cap_pid" 2>/dev/null || true
  [ -n "$cap_waiter" ] && kill "$cap_waiter" 2>/dev/null || true
  if [ "$switched_profile" = 1 ] && [ -n "$card" ]; then
    pactl set-card-profile "$card" "$playback_profile" 2>/dev/null || true
    switched_profile=0
  fi
  rm -f "$stream_tmp" "$errfile" "$capreq" "$captl" "$capexit" "$caperr"
}
trap cleanup EXIT
trap 'cleanup; exit 0' INT TERM
# The last state read by the monitor loop, rendered by publish_status.
link_word="unknown"
link_fresh=0
st_sink_id=""
st_stream_sink=""
st_volume=""
st_error=""
# The bonded speaker's address, normalized to lowercase hex without separators, so only its
# bluez_output sink is used. Never printed: device addresses stay out of logs.
rawaddr=$(tr -d '\n' < "$devices" 2>/dev/null |
  sed -n 's/.*"address"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
want=$(printf '%s' "$rawaddr" | tr 'A-F' 'a-f' | tr -d ':-_')
[ -n "$rawaddr" ] && card="bluez_card.$(printf '%s' "$rawaddr" | tr 'A-F' 'a-f' | tr ':-' '_')"
# The listener target is a stable named pipe. Opening it for reading starts a capture
# session on the speaker's HFP source; closing it restores the A2DP playback profile.
mkdir -p "$(dirname "$capturefifo")" 2>/dev/null || true
if [ -e "$capturefifo" ] && [ ! -p "$capturefifo" ]; then
  capture_target_ok=0
elif [ -e "$capturefifo" ]; then
  capture_target_ok=1
elif mkfifo -m 600 "$capturefifo" 2>/dev/null; then
  capture_target_ok=1
fi
[ "$capture_target_ok" = 1 ] && capture_target="$capturefifo"
# Print the speaker sink's index and name, space separated, or nothing when it is absent.
speaker_sink() {
  pactl list short sinks 2>/dev/null |
    while read -r id name _; do
      # Fail closed: a non-numeric id is not a usable sink index.
      case "$id" in ''|*[!0-9]*) continue ;; esac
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
  # Fail closed on a non-numeric requested id or observed sink id.
  case "$1" in ''|*[!0-9]*) return 0 ;; esac
  pactl list short sink-inputs 2>/dev/null |
    awk -v id="$1" '($1 == id) && ($2 ~ /^[0-9]+$/) { print $2; exit }'
}

# The link word from the connect loop's file and whether that file is fresh (<= 30 s), the
# same freshness rule the UDP receiver applies before draining.
read_link() {
  link_word="unknown"
  link_fresh=0
  [ -r "$status" ] || return 0
  lw=$(tr -d ' \t\r\n' < "$status" 2>/dev/null) || return 0
  case "$lw" in connected|not-connected) link_word=$lw ;; *) return 0 ;; esac
  lm=$(stat -c %Y "$status" 2>/dev/null) || return 0
  ln=$(date +%s)
  age=$((ln - lm))
  if [ "$age" -ge 0 ] && [ "$age" -le 30 ]; then link_fresh=1; fi
}

id_json() {
  case "$1" in
    ''|*[!0-9]*) printf 'null' ;;
    *) printf '"%s"' "$1" ;;
  esac
}

str_json() {
  if [ -z "$1" ]; then
    printf 'null'
    return 0
  fi
  esc=$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')
  printf '"%s"' "$esc"
}

# Print the speaker's bluez_input source as "id name", or nothing when absent.
capture_source() {
  pactl list short sources 2>/dev/null |
    while read -r id name _; do
      case "$id" in ''|*[!0-9]*) continue ;; esac
      addr=$(printf '%s' "$name" | sed -n 's/^bluez_input\.//p' |
        tr 'A-F' 'a-f' | tr -d ':_-')
      case "$addr" in
        "$want"|"$want".*)
          printf '%s %s\n' "$id" "$name"
          break
          ;;
      esac
    done
}

# Hold a write end open on the capture FIFO. The subshell unblocks when a listener opens the
# FIFO and leaves the request marker behind; the bridge then selects the capture profile.
start_capture_waiter() {
  [ "$capture_target_ok" = 1 ] || return 0
  rm -f "$capreq" 2>/dev/null || true
  rm -f "$captl" 2>/dev/null || true
  mkfifo -m 600 "$captl" 2>/dev/null || return 0
  (
    exec 3>"$capturefifo" || exit 0
    : > "$capreq" 2>/dev/null || exit 0
    read -r _ < "$captl" 2>/dev/null || true
    exec 3>&-
  ) &
  cap_waiter=$!
}

# Run pw-record from the speaker source into the listener FIFO. The wrapper records the exit
# status so the bridge can tell a closed listener (SIGPIPE/EPIPE, 141) from a capture failure.
start_capture() {
  src_id=$1
  src_name=$2
  rm -f "$capexit" "$caperr" 2>/dev/null || true
  (
    trap 'kill "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; exit 0' INT TERM
    pw-record --target="$src_name" --rate 16000 --channels 1 --format s16 - > "$capturefifo" 2>>"$caperr" &
    child=$!
    wait "$child"
    rc=$?
    printf '%s\n' "$rc" > "$capexit"
  ) &
  cap_pid=$!
  cap_src_id="$src_id"
}

# Own the speaker capture path. A listener opening the capture FIFO starts a session: switch
# the card to a source-capable profile, stream the matching bluez_input source to the FIFO, and
# restore the playback profile when the listener closes. Playback's own monitor loop keeps
# moving the stream back to the speaker sink across the profile change and reconnect.
manage_capture() {
  st_capture_device=""
  st_capture_flowing=0
  if [ "$capture_target_ok" != 1 ]; then
    st_capture_error="capture_target_failed"
    return 0
  fi
  if [ ! -f "$capreq" ]; then
    if [ -n "$cap_pid" ]; then
      kill "$cap_pid" 2>/dev/null || true
      wait "$cap_pid" 2>/dev/null || true
      cap_pid=""
    fi
    rm -f "$capexit" "$caperr" 2>/dev/null || true
    cap_src_id=""
    cap_just_started=0
    if [ "$switched_profile" = 1 ]; then
      if [ -n "$card" ] && pactl set-card-profile "$card" "$playback_profile" 2>/dev/null; then
        switched_profile=0
        echo "audio: capture profile restored to $playback_profile"
      else
        echo "audio: capture profile restore failed; retrying"
      fi
    fi
    if [ -z "$cap_waiter" ]; then
      start_capture_waiter
    fi
    st_capture_error=""
    return 0
  fi
  if [ "$switched_profile" != 1 ]; then
    if [ -z "$card" ] || ! pactl set-card-profile "$card" "$capture_profile" 2>/dev/null; then
      st_capture_error="profile_switch_failed"
      return 0
    fi
    switched_profile=1
    echo "audio: capture profile $capture_profile selected"
  fi
  line=$(capture_source)
  if [ -z "$line" ]; then
    if [ -n "$cap_pid" ]; then
      kill "$cap_pid" 2>/dev/null || true
      wait "$cap_pid" 2>/dev/null || true
      cap_pid=""
    fi
    rm -f "$capexit" "$caperr" 2>/dev/null || true
    cap_src_id=""
    cap_just_started=0
    st_capture_error="no_capture_source"
    return 0
  fi
  src_id=${line%% *}
  src_name=${line#* }
  st_capture_device="$src_id"
  if [ -n "$cap_pid" ]; then
    if [ -f "$capexit" ]; then
      rc=$(cat "$capexit" 2>/dev/null)
      wait "$cap_pid" 2>/dev/null || true
      cap_pid=""
      cap_src_id=""
      cap_just_started=0
      if [ "$rc" = 141 ] || grep -Eiq 'broken pipe|EPIPE' "$caperr" 2>/dev/null; then
        echo "audio: capture listener disconnected; restoring playback profile"
        rm -f "$capreq" 2>/dev/null || true
        if [ -n "$cap_waiter" ]; then
          kill "$cap_waiter" 2>/dev/null || true
          wait "$cap_waiter" 2>/dev/null || true
          cap_waiter=""
        fi
        if [ -n "$card" ] && pactl set-card-profile "$card" "$playback_profile" 2>/dev/null; then
          switched_profile=0
          echo "audio: capture profile restored to $playback_profile"
        fi
        rm -f "$capexit" "$caperr" 2>/dev/null || true
        st_capture_error=""
        return 0
      fi
      if [ -s "$caperr" ]; then
        echo "audio: capture pipeline stopped; retrying"
      fi
      st_capture_error="capture_failed"
      rm -f "$capexit" "$caperr" 2>/dev/null || true
      return 0
    fi
    if [ "$cap_src_id" != "$src_id" ]; then
      kill "$cap_pid" 2>/dev/null || true
      wait "$cap_pid" 2>/dev/null || true
      cap_pid=""
      cap_src_id=""
      cap_just_started=0
      rm -f "$capexit" "$caperr" 2>/dev/null || true
      return 0
    fi
    if [ "$cap_just_started" = 1 ]; then
      cap_just_started=0
      st_capture_flowing=0
      st_capture_error=""
      return 0
    fi
    st_capture_flowing=1
    st_capture_error=""
    return 0
  fi
  start_capture "$src_id" "$src_name"
  cap_just_started=1
  st_capture_flowing=0
  st_capture_error=""
  return 0
}

vol_json() {
  case "$1" in
    0|[1-9]|[1-9][0-9]|100) printf '%s' "$1" ;;
    *) printf 'null' ;;
  esac
}

# Atomically replace the machine-readable stream status file: render a sibling temp file and
# rename it into place. `written` is unix time; a consumer treats a status older than 30 s as
# UNKNOWN. `linked` and `flowing` are derived from the observed stream sink and speaker sink,
# so the file can never claim a healthy route while the stream is on another sink.
publish_status() {
  read_link
  linked=0
  if [ -n "$st_sink_id" ] && [ -n "$st_stream_sink" ] &&
    [ "$st_sink_id" = "$st_stream_sink" ]; then
    linked=1
  fi
  flowing=0
  if [ "$linked" = 1 ] && [ "$link_fresh" = 1 ] && [ "$link_word" = connected ]; then
    flowing=1
  fi
  if [ "$linked" = 1 ]; then lw=true; else lw=false; fi
  if [ "$flowing" = 1 ]; then fw=true; else fw=false; fi
  lf=false
  [ "$link_fresh" = 1 ] && lf=true
  {
    printf '{"written":%s,"link":"%s","link_fresh":%s,"speaker_sink":' \
      "$(date +%s)" "$link_word" "$lf"
    id_json "$st_sink_id"
    printf ',"stream_sink":'
    id_json "$st_stream_sink"
    printf ',"linked":%s,"flowing":%s,"volume":' "$lw" "$fw"
    vol_json "$st_volume"
    printf ',"error":'
    case "$st_error" in
      '') printf 'null' ;;
      *) printf '"%s"' "$st_error" ;;
    esac
    printf ',"capture_device":'
    id_json "$st_capture_device"
    printf ',"capture_target":'
    str_json "$capture_target"
    cf=false
    if [ "$st_capture_flowing" = 1 ] && [ "$link_fresh" = 1 ] && [ "$link_word" = connected ]; then
      cf=true
    fi
    printf ',"capture_flowing":%s,"capture_error":' "$cf"
    case "$st_capture_error" in
      '') printf 'null' ;;
      *) printf '"%s"' "$st_capture_error" ;;
    esac
    printf '}\n'
  } > "$stream_tmp" 2>/dev/null || { rm -f "$stream_tmp" 2>/dev/null; return 0; }
  mv -f "$stream_tmp" "$streamfile" 2>/dev/null || rm -f "$stream_tmp" 2>/dev/null
  return 0
}

# Record the observed front-left volume (e.g. 35% -> 35); anything else is UNKNOWN.
note_volume() {
  st_volume=""
  case "$1" in
    0%|[1-9]%|[1-9][0-9]%|100%) st_volume=${1%\%} ;;
  esac
}

# Bring the current speaker sink to the persisted desired volume. Read back after setting:
# record it as applied only when the sink matches, so a failed set or a fresh reconnect is
# retried on the next verify pass instead of being silently accepted.
sync_volume() {
  wantvol=$(read_volume)
  vol=$(sink_volume "$sink")
  note_volume "$vol"
  if [ "$sink_id" = "$applied_sink_id" ] && [ "$vol" = "${wantvol}%" ] &&
    [ "$applied_volume" = "$wantvol" ]; then
    return 0
  fi
  pactl set-sink-volume "$sink" "${wantvol}%" 2>/dev/null || true
  vol=$(sink_volume "$sink")
  note_volume "$vol"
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
  st_sink_id="$sink_id"
  st_stream_sink=""
  st_volume=""
  if [ -z "$sink" ]; then
    manage_capture
    st_error="no_speaker_sink"
    publish_status
    sleep 2
    continue
  fi
  wantvol=$(read_volume)
  pactl set-sink-volume "$sink" "${wantvol}%" 2>/dev/null || true
  vol=$(sink_volume "$sink")
  note_volume "$vol"
  echo "audio: speaker sink found; volume ${vol:-UNKNOWN}"
  applied_sink_id=""
  applied_volume=""
  if [ "$vol" = "${wantvol}%" ]; then
    applied_sink_id=$sink_id
    applied_volume=$wantvol
  fi
  before=$(pactl list short sink-inputs 2>/dev/null | awk '{printf "%s ", $1}')
  : > "$errfile" 2>/dev/null || true
  "$bin" receive 0.0.0.0 "$port" "$status" 2>"$errfile" |
    pw-play --target="$sink" --rate 48000 --channels 2 --format s16 - 2>>"$errfile" &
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
    st_stream_sink="$on"
    if [ "$on" = "$sink_id" ]; then
      echo "audio: stream linked to the speaker sink"
      linked=1
      st_error=""
    else
      echo "audio: stream not on the speaker sink; restarting"
      if [ -z "$on" ]; then st_error="stream_vanished"; else st_error="move_failed"; fi
    fi
  else
    echo "audio: stream did not appear; restarting"
    st_error="stream_missing"
  fi
  manage_capture
  publish_status
  if [ "$linked" = 1 ]; then
    state=linked
    while kill -0 "$play_pid" 2>/dev/null; do
      sleep "$verify"
      manage_capture
      kill -0 "$play_pid" 2>/dev/null || break
      line=$(speaker_sink)
      if [ -n "$line" ]; then
        sink_id=${line%% *}
        sink=${line#* }
      else
        sink_id=""
        sink=""
      fi
      st_sink_id="$sink_id"
      on=$(input_sink "$input")
      st_stream_sink="$on"
      if [ -z "$on" ]; then
        echo "audio: stream sink-input vanished; restarting"
        st_error="stream_vanished"
        publish_status
        break
      fi
      if [ -z "$sink" ]; then
        if [ "$state" != lost ]; then
          echo "audio: speaker sink lost; waiting for it to return"
          state=lost
        fi
        applied_sink_id=""
        applied_volume=""
        st_volume=""
        st_error="no_speaker_sink"
        publish_status
        continue
      fi
      if [ "$on" = "$sink_id" ]; then
        sync_volume
        st_error=""
        if [ "$state" != linked ]; then
          echo "audio: stream linked to the speaker sink"
          state=linked
        fi
        publish_status
        continue
      fi
      echo "audio: stream left the speaker sink; moving it back"
      pactl move-sink-input "$input" "$sink_id" 2>/dev/null || true
      on=$(input_sink "$input")
      st_stream_sink="$on"
      if [ "$on" = "$sink_id" ]; then
        sync_volume
        st_error=""
        echo "audio: stream linked to the speaker sink"
        state=linked
      else
        echo "audio: stream not on the speaker sink; will retry move"
        if [ -z "$on" ]; then st_error="stream_vanished"; else st_error="move_back_failed"; fi
      fi
      publish_status
      [ "$state" = linked ] || break
    done
  fi
  kill "$play_pid" 2>/dev/null || true
  wait "$play_pid" 2>/dev/null || true
  # The pipeline is gone; the sink-input with it. Never leave the last status claiming a
  # stream that is no longer running.
  if [ "$linked" = 1 ] && [ -z "$st_error" ]; then
    if [ -s "$errfile" ]; then st_error="pipeline_error"; else st_error="pipeline_stopped"; fi
  fi
  st_stream_sink=""
  st_volume=""
  manage_capture
  publish_status
  rm -f "$errfile" 2>/dev/null || true
  echo "audio: playback stopped; retrying"
  sleep 2
done

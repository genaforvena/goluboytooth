#!/bin/sh
# Hub audio path: UDP receiver -> PipeWire playback to the BlueZ speaker sink only.
# Never changes or targets the default output. Prints no device address.
set -u
# Takes no arguments. Any argument (--help, an unknown option, a stray word) must print usage
# and exit before touching PipeWire, the FIFO or status files: otherwise a probe or a typo
# starts a second bridge beside goluboytooth-audio.service, racing its recorder and status.
# The service runs it bare; for status use `goluboytooth --once DEVICES.json [STATUS_FILE]`.
if [ "$#" -gt 0 ]; then
    printf '%s\n' "usage: gbt-audio (takes no arguments; runs the hub audio bridge)"
    exit 3
fi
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
streamfifo="${TMPDIR:-/tmp}/gbt-audio-stream.$$"
capturefifo="${GBT_CAPTURE_FIFO:-${XDG_CONFIG_HOME:-$HOME/.config}/goluboytooth/capture.fifo}"
capturedir="${GBT_CAPTURE_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/goluboytooth/capture.d}"
# HFP mSBC delivers comfort noise instead of room speech on the Bose; CVSD carries speech.
capture_profile="${GBT_CAPTURE_PROFILE:-headset-head-unit-cvsd}"
playback_profile="${GBT_PLAYBACK_PROFILE:-a2dp-sink}"
capreq="${streamfile}.capture.$$"
capgo="${streamfile}.capture-go.$$"
capstop="${streamfile}.capture-stop.$$"
capexit="${streamfile}.capture-exit.$$"
cap_pid_file="${streamfile}.capture.pid"
capraw="${streamfile}.capture.raw"
capfan="${streamfile}.capture.fan"
capattach="${streamfile}.capture.primary"
caplevel="${streamfile}.capture.level"
caperr="${TMPDIR:-/tmp}/gbt-capture-err.$$"
capture_target=""
capture_target_ok=0
cap_pid=""
play_pid=""
rx_pid=""
cap_src_id=""
cap_started=0
cap_just_started=0
switched_profile=0
blind_restore_done=0
a2dp_restore_done=0
a2dp_last_avail=""
blind_capture_profile_attempts=0
st_capture_device=""
st_capture_flowing=0
st_capture_error=""
st_capture_rms=""
st_capture_nonzero_share=""
card=""
mkdir -p "$(dirname "$streamfile")" 2>/dev/null || true
# Stop a playback child with a bounded wait: pw-play on the hub blocks SIGTERM (observed with
# SIGTERM pending in /proc/<pid>/status), so a bare wait would wedge the bridge forever.
stop_pid() {
  p=$1
  [ -n "$p" ] || return 0
  kill "$p" 2>/dev/null || true
  n=0
  while kill -0 "$p" 2>/dev/null; do
    st=""
    [ -r "/proc/$p/stat" ] && read -r _ _ st _ < "/proc/$p/stat" 2>/dev/null
    [ "$st" = Z ] && break
    [ "$n" -ge 10 ] && break
    sleep 0.1 2>/dev/null || true
    n=$((n + 1))
  done
  if kill -0 "$p" 2>/dev/null; then
    st=""
    [ -r "/proc/$p/stat" ] && read -r _ _ st _ < "/proc/$p/stat" 2>/dev/null
    [ "$st" = Z ] || kill -9 "$p" 2>/dev/null || true
  fi
  wait "$p" 2>/dev/null || true
}
cleanup() {
  if [ -n "$play_pid" ]; then
    stop_pid "$play_pid"
    play_pid=""
  fi
  if [ -n "$rx_pid" ]; then
    stop_pid "$rx_pid"
    rx_pid=""
  fi
  if [ -n "$cap_pid" ]; then
    kill "$cap_pid" 2>/dev/null || true
    wait "$cap_pid" 2>/dev/null || true
    cap_pid=""
  fi
  if [ "$switched_profile" = 1 ] && [ -n "$card" ]; then
    pactl set-card-profile "$card" "$playback_profile" 2>/dev/null || true
    switched_profile=0
  fi
  rm -f "$stream_tmp" "$errfile" "$streamfifo" "$capreq" "$capgo" "$capstop" "$capexit" "$caperr" "$cap_pid_file" "$capraw" "$capfan" "$capattach" "$caplevel"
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
# BlueZ names the pactl card and its source in uppercase hex (bluez_card.AA_BB_CC_DD_EE_FF);
# set-card-profile is case-sensitive, so keep that exact form.
[ -n "$rawaddr" ] && card="bluez_card.$(printf '%s' "$rawaddr" | tr 'a-f' 'A-F' | tr ':-' '_')"
# The listener target is a stable named pipe. Opening it for reading starts a capture
# session on the speaker's HFP source; closing it restores the A2DP playback profile.
mkdir -p "$(dirname "$capturefifo")" 2>/dev/null || true
mkdir -p "$capturedir" 2>/dev/null || true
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

# Print the front-left (or mono) volume of the given sink as a percentage (e.g. 35%), or nothing.
sink_volume() {
  pactl get-sink-volume "$1" 2>/dev/null |
    sed -n -e 's/.*front-left: *[0-9]* *\/ *\([0-9]*%\).*/\1/p' \
      -e 's/.*mono: *[0-9]* *\/ *\([0-9]*%\).*/\1/p'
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

# The card's active profile, or nothing when it cannot be read.
card_profile() {
  [ -n "$card" ] || return 0
  pactl list cards 2>/dev/null | awk -v c="$card" '
    index(tolower($0), "name: " tolower(c)) > 0 { found = 1 }
    found && /^[ \t]*Card #/ { exit }
    found && /Active Profile:/ {
      sub(/^[ \t]*Active Profile:[ \t]*/, "")
      sub(/[ \t\r]*$/, "")
      print
      exit
    }'
}

# Print "yes" or "no" for whether the card offers an available a2dp-sink profile, or
# nothing when the card or that profile entry cannot be read.
card_a2dp_available() {
  [ -n "$card" ] || return 0
  pactl list cards 2>/dev/null | awk -v c="$card" '
    index(tolower($0), "name: " tolower(c)) > 0 { found = 1; next }
    found && /^[ \t]*Card #/ { exit }
    found && /^[ \t]*Profiles:/ { in_profiles = 1; next }
    found && /^[ \t]*Active Profile:/ { saw_active = 1; exit }
    in_profiles && /^[ \t]*a2dp-sink:/ {
      saw = 1
      if ($0 ~ /available:[ \t]*yes/) print "yes"
      else if ($0 ~ /available:[ \t]*no/) print "no"
      exit
    }
    END {
      if (found && in_profiles && saw_active && !saw) print "no"
    }'
}

# Restore the playback profile whenever observation shows the card is not on it. This is
# idempotent, so a restart after kill -9 recovers a card left on the capture profile.
restore_playback_profile() {
  [ -n "$card" ] || { switched_profile=0; return 0; }
  cur=$(card_profile)
  if [ -z "$cur" ]; then
    # An unreadable profile is UNKNOWN, not evidence of the wrong profile. Try one
    # bounded restore per bridge start or completed capture session (capexit path) so a
    # card left on the capture profile by kill -9 is not stranded, then stop instead of
    # retrying every tick. A waiter that exits because its listener closed before any
    # capture started is not a session end and must not reset this budget.
    [ "$blind_restore_done" = 1 ] && return 0
    blind_restore_done=1
    if pactl set-card-profile "$card" "$playback_profile" 2>/dev/null; then
      switched_profile=0
      echo "audio: capture profile restored to $playback_profile"
      return 0
    fi
    echo "audio: capture profile restore failed; profile unreadable, not retrying"
    return 1
  fi
  if [ "$cur" = "$playback_profile" ]; then
    switched_profile=0
    return 0
  fi
  # When the card lists no a2dp-sink profile at all (the link is HFP-only), the restore
  # cannot succeed. Try at most once until A2DP becomes available again or a capture
  # session ends, instead of calling pactl and logging the same failure every tick.
  a2dp_unavailable=0
  avail=$(card_a2dp_available)
  if [ "$avail" != "$a2dp_last_avail" ]; then
    # A2DP availability changed (or became observable); allow one fresh restore.
    a2dp_restore_done=0
    a2dp_last_avail=$avail
  fi
  if [ "$avail" = "no" ]; then
    a2dp_unavailable=1
  fi
  # A claimed success is bounded until the card actually changes profile, availability
  # changes, or a capture session ends; a failed call still retries every tick.
  [ "$a2dp_restore_done" = 1 ] && return 0
  [ "$a2dp_unavailable" = 1 ] && a2dp_restore_done=1
  if pactl set-card-profile "$card" "$playback_profile" 2>/dev/null; then
    switched_profile=0
    a2dp_restore_done=1
    echo "audio: capture profile restored to $playback_profile"
    return 0
  fi
  if [ "$a2dp_unavailable" = 1 ]; then
    echo "audio: capture profile restore failed; a2dp-sink unavailable, not retrying"
  else
    echo "audio: capture profile restore failed; retrying"
  fi
  return 1
}

# Reap a capture subshell left behind by a previous bridge that was killed hard. The pidfile
# is per stream-status path; verify the process command line before killing it.
reap_orphan_capture() {
  if [ -f "$cap_pid_file" ]; then
    pid=$(cat "$cap_pid_file" 2>/dev/null)
    case "$pid" in ''|*[!0-9]*) pid="" ;; esac
    if [ -n "$pid" ] && [ "$pid" != "$$" ] && kill -0 "$pid" 2>/dev/null; then
      cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
      case "$cmd" in
        *gbt-audio*)
          # The waiter kills its recorder on TERM; give it enough time to finish that
          # teardown (and exit) before falling back to KILL on the waiter alone.
          kill "$pid" 2>/dev/null || true
          n=0
          while [ "$n" -lt 30 ]; do
            kill -0 "$pid" 2>/dev/null || break
            st=""
            if [ -r "/proc/$pid/stat" ]; then
              read -r _ _ st _ < "/proc/$pid/stat" 2>/dev/null || true
            fi
            [ "$st" = Z ] && break
            sleep 0.1 2>/dev/null || true
            n=$((n + 1))
          done
          if kill -0 "$pid" 2>/dev/null; then
            st=""
            if [ -r "/proc/$pid/stat" ]; then
              read -r _ _ st _ < "/proc/$pid/stat" 2>/dev/null || true
            fi
            [ "$st" = Z ] || kill -9 "$pid" 2>/dev/null || true
          fi
          ;;
      esac
    fi
  fi
  rm -f "$streamfile".capture* 2>/dev/null || true
}

# Own one capture session in a background subshell. Any consumer present (a reader of the
# primary capture FIFO or of a subscriber FIFO in capturedir) starts a session: switch the card
# to a source-capable profile and stream one pw-record copy through `netaudio meter` and
# `netaudio fanout`, which copies it to the primary FIFO and every live subscriber FIFO. The
# fanout pairs with the primary listener by a blocking write open and creates capattach while
# that pair is open; subscriber presence is a zero-byte non-blocking write open of the FIFO
# (GNU dd oflag=nonblock fails with ENXIO when no reader exists), so no probe bytes ever enter
# the audio stream. The session ends only when the last consumer closes; transient recorder
# failures keep the session and fanout alive and reissue the recording. The bridge writes the
# source name to capgo when ready.
start_capture_waiter() {
  [ "$capture_target_ok" = 1 ] || return 0
  (
    child=""
    rec=""
    fan=""
    # Terminate a recorder and bound the wait: a recorder that ignores TERM must not wedge the
    # waiter (and the bridge waiting on it) forever. An already-dead zombie is reaped at once.
    stop_child() {
      p=$1
      [ -n "$p" ] || return 0
      kill "$p" 2>/dev/null || true
      n=0
      while kill -0 "$p" 2>/dev/null; do
        st=""
        [ -r "/proc/$p/stat" ] && read -r _ _ st _ < "/proc/$p/stat" 2>/dev/null
        [ "$st" = Z ] && break
        [ "$n" -ge 10 ] && break
        sleep 0.1 2>/dev/null || true
        n=$((n + 1))
      done
      if kill -0 "$p" 2>/dev/null; then
        st=""
        [ -r "/proc/$p/stat" ] && read -r _ _ st _ < "/proc/$p/stat" 2>/dev/null
        [ "$st" = Z ] || kill -9 "$p" 2>/dev/null || true
      fi
      wait "$p" 2>/dev/null || true
    }
    stop_fan() {
      if [ -n "$fan" ]; then
        kill -9 "$fan" 2>/dev/null || true
        wait "$fan" 2>/dev/null || true
        fan=""
      fi
    }
    on_term() {
      # A TERM to the waiter is the bridge reaping a killed session: kill the meter, the
      # recorder and the fanout immediately so the waiter cannot die first and leave any
      # orphaned.
      stop_fan
      if [ -n "$child" ]; then
        kill -9 "$child" 2>/dev/null || true
        wait "$child" 2>/dev/null || true
        child=""
      fi
      if [ -n "$rec" ]; then
        kill -9 "$rec" 2>/dev/null || true
        wait "$rec" 2>/dev/null || true
        rec=""
      fi
      rm -f "$cap_pid_file" "$capgo" "$capstop" "$capraw" "$capfan" "$capattach" "$caplevel" 2>/dev/null || true
      exit 0
    }
    trap 'on_term' TERM INT
    # Any reader attached: the primary FIFO (its fanout blocking-open has paired and
    # created capattach) or a subscriber FIFO opened read-write by a recording. Never
    # probe the primary FIFO: an open-and-close writer would hand a blocking listener
    # EOF before the fanout pairs. Subscriber probes are zero-byte non-blocking opens;
    # a read-write subscriber keeps its own writer side open across the probe.
    any_consumer() {
      kill -0 "$fan" 2>/dev/null || return 1
      if [ -f "$capattach" ]; then
        # capattach means the fanout already holds a writer open on the primary FIFO,
        # so a non-blocking probe writer cannot hand a listener EOF. It fails with
        # ENXIO once the listener closes even when no audio ever flowed to notice a
        # dead pipe; without this, the last close with no source would leave the card
        # on the capture profile.
        dd if=/dev/null of="$capturefifo" oflag=nonblock bs=1 count=1 2>/dev/null && return 0
      fi
      for cfile in "$capturedir"/*; do
        [ -p "$cfile" ] || continue
        dd if=/dev/null of="$cfile" oflag=nonblock bs=1 count=1 2>/dev/null && return 0
      done
      return 1
    }
    # One private raw pipe carries pw-record's bytes to the meter; one pipe carries the meter's
    # copy to the shared fanout, which owns the primary and subscriber FIFOs for the session.
    rm -f "$capraw" "$capfan" "$capattach" 2>/dev/null || true
    mkfifo "$capraw" 2>/dev/null || true
    mkfifo "$capfan" 2>/dev/null || true
    # Start the fanout before waiting: its primary-outlet thread does the blocking open that
    # pairs with Mishe's blocking listener open, and its O_RDWR stdin keeps it alive across
    # source gaps. Once a primary listener pairs, capattach exists.
    "$bin" fanout "$capturefifo" "$capturedir" "$capattach" <>"$capfan" 2>>"$caperr" &
    fan=$!
    # Wait for the first consumer, then ask the bridge to start capture.
    while ! any_consumer; do
      kill -0 "$fan" 2>/dev/null || exit 0
      sleep 0.1 2>/dev/null || true
    done
    : > "$capreq" 2>/dev/null || {
      stop_fan
      rm -f "$capraw" "$capfan" "$capattach" "$cap_pid_file" 2>/dev/null || true
      exit 0
    }
    while :; do
      rm -f "$capstop" 2>/dev/null || true
      while [ ! -f "$capgo" ]; do
        if ! any_consumer; then
          # The last consumer closed before any recorder started (for example while the
          # card reported no source). Record the session end so the bridge reaps this
          # waiter and restores the playback profile instead of trusting a zombie pid.
          printf '%s\n' 141 > "$capexit" 2>/dev/null || true
          stop_fan
          rm -f "$capreq" "$cap_pid_file" "$capraw" "$capfan" "$capattach" 2>/dev/null || true
          exit 0
        fi
        sleep 0.1 2>/dev/null || true
      done
      IFS= read -r src_name < "$capgo" 2>/dev/null || src_name=""
      rm -f "$capgo" 2>/dev/null || true
      if [ -z "$src_name" ]; then
        printf '%s\n' 141 > "$capexit" 2>/dev/null || true
        stop_fan
        rm -f "$capreq" "$cap_pid_file" "$capraw" "$capfan" "$capattach" "$capstop" 2>/dev/null || true
        exit 0
      fi
      # A new session starts with no level reading; the first fresh window comes from this
      # recorder, never from the previous session.
      rm -f "$caplevel" 2>/dev/null || true
      pw-record --target="$src_name" --rate 16000 --channels 1 --format s16 - > "$capraw" 2>>"$caperr" &
      rec=$!
      "$bin" meter "$caplevel" < "$capraw" > "$capfan" 2>>"$caperr" &
      child=$!
      listener_gone=0
      restart=0
      while kill -0 "$child" 2>/dev/null; do
        sleep 0.1 2>/dev/null || true
        if ! any_consumer; then
          listener_gone=1
          break
        fi
        if [ -f "$capstop" ] || [ -f "$capgo" ]; then
          restart=1
          break
        fi
      done
      if [ "$listener_gone" = 1 ]; then
        stop_child "$child"
        child=""
        stop_child "$rec"
        rec=""
        stop_fan
        rc=141
      elif [ "$restart" = 1 ]; then
        # Keep the fanout and its open FIFOs alive across a recorder restart so no consumer
        # sees an EOF; let the outer loop read the next source from capgo.
        stop_child "$child"
        child=""
        stop_child "$rec"
        rec=""
        continue
      else
        wait "$child"
        rc=$?
        child=""
        stop_child "$rec"
        rec=""
      fi
      printf '%s\n' "$rc" > "$capexit" 2>/dev/null || true
      if [ "$rc" = 141 ]; then
        stop_fan
        rm -f "$cap_pid_file" "$capraw" "$capfan" "$capattach" "$caplevel" "$capstop" 2>/dev/null || true
        exit 0
      fi
    done
  ) &
  cap_pid=$!
  # In POSIX sh `$$` inside ( ) is still the bridge PID; record the child pid the parent
  # just spawned so a restart reaps the waiter and its pw-record, never itself.
  printf '%s\n' "$cap_pid" > "$cap_pid_file" 2>/dev/null || true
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
    blind_capture_profile_attempts=0
    if [ -n "$cap_pid" ]; then
      if [ -f "$capexit" ] || ! kill -0 "$cap_pid" 2>/dev/null; then
        wait "$cap_pid" 2>/dev/null || true
        cap_pid=""
        cap_started=0
        cap_just_started=0
        cap_src_id=""
        # A waiter reaped here ended a capture session (for example the listener closed
        # after the bridge selected the capture profile but before recording started), so
        # allow one fresh playback restore even if an earlier success is still bounded.
        a2dp_restore_done=0
        rm -f "$capexit" "$caperr" "$capgo" "$caplevel" 2>/dev/null || true
      fi
    fi
    restore_playback_profile || true
    if [ -z "$cap_pid" ]; then
      start_capture_waiter
    fi
    st_capture_error=""
    return 0
  fi
  if [ -f "$capexit" ]; then
    rc=$(cat "$capexit" 2>/dev/null)
    st_capture_device="$cap_src_id"
    if [ "$rc" = 141 ] || grep -Eiq 'broken pipe|EPIPE' "$caperr" 2>/dev/null; then
      wait "$cap_pid" 2>/dev/null || true
      cap_pid=""
      cap_started=0
      cap_just_started=0
      cap_src_id=""
      blind_restore_done=0
      a2dp_restore_done=0
      blind_capture_profile_attempts=0
      echo "audio: capture listener disconnected; restoring playback profile"
      rm -f "$capreq" "$capgo" "$capstop" "$caplevel" 2>/dev/null || true
      restore_playback_profile || true
      rm -f "$capexit" "$caperr" 2>/dev/null || true
      st_capture_error=""
      return 0
    fi
    if [ -s "$caperr" ]; then
      echo "audio: capture pipeline stopped; retrying"
    fi
    cap_started=0
    cap_just_started=0
    st_capture_error="capture_failed"
    # The waiter still holds the open FIFO, so the listener stays attached; the next tick
    # reissues the recording on the same descriptor rather than restoring playback underneath.
    rm -f "$capgo" "$capexit" "$caperr" "$caplevel" 2>/dev/null || true
    return 0
  fi
  if [ -z "$cap_pid" ] || ! kill -0 "$cap_pid" 2>/dev/null; then
    if [ -n "$cap_pid" ]; then wait "$cap_pid" 2>/dev/null || true; fi
    cap_pid=""
    cap_started=0
    cap_just_started=0
    cap_src_id=""
    blind_capture_profile_attempts=0
    rm -f "$capreq" "$capgo" "$capexit" "$caperr" "$caplevel" 2>/dev/null || true
    start_capture_waiter
    line=$(capture_source)
    if [ -n "$line" ]; then st_capture_device="${line%% *}"; fi
    return 0
  fi
  if [ "$cap_started" != 1 ]; then
    # Trust the card's observed profile over our own switch flag: BlueZ can reset the
    # card to a2dp-sink mid-session (e.g. a SCO link drop) while the listener stays
    # attached, which removes the capture source; re-select capture so capture resumes.
    cur_profile=$(card_profile)
    need_profile=0
    if [ -z "$cur_profile" ]; then
      # Unreadable profile is not evidence either way. If the capture source is also gone
      # after a reset, make a bounded number of blind capture-profile attempts so a single
      # transient pactl failure does not strand the card until the listener reconnects.
      if [ "$switched_profile" != 1 ]; then
        need_profile=1
      elif [ "$blind_capture_profile_attempts" -lt 3 ] && [ -z "$(capture_source)" ]; then
        blind_capture_profile_attempts=$((blind_capture_profile_attempts + 1))
        need_profile=1
      fi
    elif [ "$cur_profile" = "$capture_profile" ]; then
      switched_profile=1
      blind_capture_profile_attempts=0
      # The card is on the capture profile for an active listener: when this session ends,
      # restore playback even if a previous restore's claimed success is still bounded.
      a2dp_restore_done=0
    else
      need_profile=1
    fi
    if [ "$need_profile" = 1 ]; then
      if [ -z "$card" ] || ! pactl set-card-profile "$card" "$capture_profile" 2>/dev/null; then
        st_capture_error="profile_switch_failed"
        return 0
      fi
      switched_profile=1
      a2dp_restore_done=0
      echo "audio: capture profile $capture_profile selected"
    fi
    line=$(capture_source)
    if [ -z "$line" ]; then
      st_capture_error="no_capture_source"
      return 0
    fi
    src_id=${line%% *}
    src_name=${line#* }
    st_capture_device="$src_id"
    cap_src_id="$src_id"
    # A new source supersedes any pending pause from an earlier gap: clear capstop before
    # publishing capgo so a waiter that missed the outer clear cannot stop this new recorder
    # as soon as it starts and then wait forever for an already-consumed capgo.
    rm -f "$capstop" 2>/dev/null || true
    if ! printf '%s\n' "$src_name" > "${capgo}.tmp" 2>/dev/null ||
      ! mv "${capgo}.tmp" "$capgo" 2>/dev/null; then
      rm -f "${capgo}.tmp" 2>/dev/null || true
      st_capture_error="capture_failed"
      return 0
    fi
    cap_started=1
    cap_just_started=1
    blind_capture_profile_attempts=0
    st_capture_flowing=0
    return 0
  fi
  line=$(capture_source)
  if [ -z "$line" ]; then
    # A transient source gap must not close the FIFO writer: keep the listener attached,
    # halt the recorder via capstop, and restart it through capgo when the source returns.
    st_capture_device="$cap_src_id"
    st_capture_flowing=0
    cap_started=0
    cap_just_started=0
    cap_src_id=""
    st_capture_error="no_capture_source"
    : > "$capstop" 2>/dev/null || true
    rm -f "$capgo" "$capexit" "$caperr" "$caplevel" 2>/dev/null || true
    return 0
  fi
  src_id=${line%% *}
  st_capture_device="$cap_src_id"
  if [ "$cap_src_id" != "$src_id" ]; then
    # Mid-session source change (BlueZ re-creates bluez_input): keep the listener attached
    # and restart the recorder on the new source on the next pass, never restore playback.
    st_capture_flowing=0
    cap_started=0
    cap_just_started=0
    rm -f "$capgo" "$capexit" "$caperr" "$caplevel" 2>/dev/null || true
    return 0
  fi
  if [ "$cap_just_started" = 1 ]; then
    cap_just_started=0
    st_capture_flowing=0
    return 0
  fi
  st_capture_flowing=1
  st_capture_error=""
  return 0
}

vol_json() {
  case "$1" in
    0|[1-9]|[1-9][0-9]|100) printf '%s' "$1" ;;
    *) printf 'null' ;;
  esac
}

# Read the capture content level published by the meter, only when fresh (<= 3 s). A missing,
# malformed or stale level file leaves both fields null: never a guess at the microphone level.
read_level() {
  st_capture_rms=""
  st_capture_nonzero_share=""
  [ -r "$caplevel" ] || return 0
  lv_t=""
  lv_rms=""
  lv_share=""
  read -r lv_t lv_rms lv_share _ < "$caplevel" 2>/dev/null || return 0
  # Canonical decimal digits only and bounded length before any arithmetic or numeric test:
  # this runs in the bridge shell, where dash aborts on an octal-looking "08" or overflows
  # on a huge integer, and a malformed level file must yield null, never kill the bridge.
  case "$lv_t" in ''|*[!0-9]*) return 0 ;; esac
  case "$lv_t" in 0*|???????????*) return 0 ;; esac
  case "$lv_rms" in ''|*[!0-9]*|0?*) return 0 ;; esac
  case "$lv_rms" in ??????*) return 0 ;; esac
  case "$lv_share" in ''|*[!0-9]*|0?*) return 0 ;; esac
  case "$lv_share" in ????*) return 0 ;; esac
  now=$(date +%s)
  age=$((now - lv_t))
  [ "$age" -ge 0 ] && [ "$age" -le 3 ] || return 0
  [ "$lv_rms" -le 32768 ] || return 0
  [ "$lv_share" -le 100 ] || return 0
  st_capture_rms="$lv_rms"
  st_capture_nonzero_share="$lv_share"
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
    st_capture_rms=""
    st_capture_nonzero_share=""
    if [ "$cf" = true ]; then read_level; fi
    printf ',"capture_rms":'
    if [ -n "$st_capture_rms" ]; then printf '%s' "$st_capture_rms"; else printf 'null'; fi
    printf ',"capture_nonzero_share":'
    if [ -n "$st_capture_nonzero_share" ]; then printf '%s' "$st_capture_nonzero_share"; else printf 'null'; fi
    printf ',"card_profile":'
    str_json "$(card_profile)"
    printf ',"a2dp_sink_available":'
    case "$(card_a2dp_available)" in
      yes) printf 'true' ;;
      no) printf 'false' ;;
      *) printf 'null' ;;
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
# A previous bridge killed with SIGKILL may have left a capture subshell and its pw-record
# behind; reap that process before taking over the FIFO and card.
reap_orphan_capture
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
  # A FIFO keeps both pipeline pids as direct children of this shell ($! of a pipeline only
  # names the last command), so teardown stops the receiver too and never leaves it bound.
  rm -f "$streamfifo" 2>/dev/null || true
  mkfifo "$streamfifo" 2>/dev/null || true
  "$bin" receive 0.0.0.0 "$port" "$status" >"$streamfifo" 2>"$errfile" &
  rx_pid=$!
  pw-play --target="$sink" --rate 48000 --channels 2 --format s16 - <"$streamfifo" 2>>"$errfile" &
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
  stop_pid "$play_pid"
  play_pid=""
  stop_pid "$rx_pid"
  rx_pid=""
  rm -f "$streamfifo" 2>/dev/null || true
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

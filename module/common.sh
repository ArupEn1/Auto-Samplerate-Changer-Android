#!/system/bin/sh
# Shared helpers (sourced by customize.sh, bprate, bpcheck)
BP_STATE=${BP_STATE:-/data/adb/usb_dac_bitperfect}
BP_MODDIR=${BP_MODDIR:-/data/adb/modules/usb_dac_bitperfect}
BB=""
for b in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
  [ -x "$b" ] && BB="$b" && break
done
awkc() { if [ -n "$BB" ]; then "$BB" awk "$@"; else awk "$@"; fi; }

# real path ($1) -> overlay path inside module dir ($2)
modpath() {
  case "$1" in
    /system/*) echo "$2/system${1#/system}" ;;
    *) echo "$2/system$1" ;;
  esac
}

# Rewrite samplingRates inside USB *source* mixPorts only (skips BIT_PERFECT ports).
# $1=src $2=dst $3=rate
patch_policy() {
  tdb=1; [ -f "$BP_STATE/keep_deep_buffer" ] && tdb=0
  tpo=0; [ -f "$BP_STATE/trim_primary" ] && tpo=1
  awkc -v rate="$3" -v tdb="$tdb" -v tpo="$tpo" '
  BEGIN { inb = 0; inr = 0 }
  {
    line = $0
    # drop deep_buffer (and, if "bprate primary trim" is on, "primary output") from the USB routes so media lands on the pinned hifi_playback output
    if (tdb == 1 || tpo == 1) {
      if (line ~ /<route/ && line ~ /sink="USB (Device|Headset) Out"/) inr = 1
      if (inr && match(line, /sources="[^"]*"/)) {
        src = substr(line, RSTART + 9, RLENGTH - 10); n = split(src, p, ","); out = ""
        for (i = 1; i <= n; i++) if (!(tdb == 1 && p[i] == "deep_buffer") && !(tpo == 1 && p[i] == "primary output")) out = (out == "" ? p[i] : out "," p[i])
        line = substr(line, 1, RSTART + 8) out "\"" substr(line, RSTART + RLENGTH)
      }
      if (inr && line ~ /\/>/) inr = 0
    }
    # Qualcomm dynamic mixPort without profiles: give it one fixed profile (otherwise policy picks the DAC maximum)
    if (!inb && line ~ /<mixPort/ && line ~ /name="hifi_playback"/ && line ~ /\/>[ \t]*$/ && line !~ /profile/) {
      sub(/[ \t]*\/>[ \t]*$/, "><profile name=\"\" format=\"AUDIO_FORMAT_PCM_32_BIT\" samplingRates=\"" rate "\" channelMasks=\"AUDIO_CHANNEL_OUT_STEREO\"/></mixPort>", line)
      print line; next
    }
    if (!inb && line ~ /<mixPort/ && line !~ /role="sink"/ && tolower(line) ~ /name="[^"]*usb[^"]*"/ && line !~ /BIT_PERFECT/) inb = 1
    if (inb) {
      if (line ~ /samplingRates="[^"]*"/) sub(/samplingRates="[^"]*"/, "samplingRates=\"" rate "\"", line)
      if (line ~ /<\/mixPort>/ || (line ~ /<mixPort/ && line ~ /\/>[ \t]*$/)) inb = 0
    }
    print line
  }' "$1" > "$2"
}

# sanity: same line count + same mixPort count
patch_ok() {
  [ -s "$1" ] && [ -s "$2" ] || return 1
  [ "$(wc -l < "$1")" = "$(wc -l < "$2")" ] || return 1
  [ "$(grep -c '<mixPort' "$1")" = "$(grep -c '<mixPort' "$2")" ] || return 1
  return 0
}

# ---- v0.2: auto-follow helpers ----
# Which AudioFlinger output devices count as "the DAC path". Default: USB only. With the experimental jack flag
# (bprate jack on) a wired 3.5 mm headset/headphone output counts too.
# BP_KIND (set by bpfollow while profiles are on) narrows it to the one output that is in use right now.
out_re() {
  case "$BP_KIND" in usb) echo "AUDIO_DEVICE_OUT_USB"; return ;; jack) echo "AUDIO_DEVICE_OUT_WIRED_HEAD"; return ;; esac
  if jack_on; then echo "AUDIO_DEVICE_OUT_(USB|WIRED_HEAD)"; else echo "AUDIO_DEVICE_OUT_USB"; fi
}
# The jack counts as an output when the flag is on, or when per-output profiles are on and the jack has a profile
jack_on() { [ -f "$BP_STATE/jack" ] || { profiles_on && [ -s "$BP_STATE/prof_jack" ]; }; }
# Extended sample rates (352.8 / 384 kHz) for the 3.5 mm jack: off by default, then the jack is never asked for more than 192 kHz.
# The jack lists no rates, so this is a trial (it worked on an LG V30+). USB DACs are not affected: they use the rates the DAC lists.
ext_on() { [ -f "$BP_STATE/extended" ]; }
rate_cap() { if ext_on; then echo 384000; else echo 192000; fi; }
# Rate to ask for when there is no USB DAC (jack only): the track rate, halved once if above the cap (no DAC rate list to check)
jack_pick_rate() {
  r=$1; _mx=$(rate_cap); [ "$r" -gt "$_mx" ] && r=$(( r / 2 ))
  case $r in 44100|48000|88200|96000|176400|192000|352800|384000) [ "$r" -le "$_mx" ] && echo "$r" ;; esac
}
# The jack follows the rate only in modes that change the internal outputs; these modes keep them at 48 kHz (per the backend's docs)
jack_mode_ok() { case "$(sr_flags)" in --bypass-offload-safer|--offload-safer|--safe|--safest|--safest-auto) return 1 ;; *) return 0 ;; esac; }
# The signature of the USB driver's 96 kHz lock: a rate above 96 kHz was asked for, and the mixer sits at or under 96 kHz.
# lock_signature <rate asked for> <mixer rate now>
lock_signature() { [ "$1" -gt 96000 ] 2>/dev/null && [ -n "$2" ] && [ "$2" -gt 0 ] 2>/dev/null && [ "$2" -le 96000 ]; }
# zyhk's backend only prints its 96 kHz warning when none of these modules is installed (it cannot tell whether the phone really has the lock)
unlocker_present() {
  for _um in usb-samplerate-unlocker audio-samplerate-changer hifi-maximizer-mod; do
    [ -e "${BP_MODROOT:-/data/adb/modules}/$_um" ] && return 0
  done
  return 1
}
usb_card() { for c in "${BP_ASOUND:-/proc/asound}"/card*; do [ -f "$c/usbid" ] && { echo "$c"; return; }; done; }

# ---- finer media volume steps (bprate volsteps): off by default, applied at boot by post-fs-data.sh ----
# Android has 15 media volume steps. ro.config.media_vol_steps can raise that; the setting is kept in the state dir so it survives module updates.
VOLSTEPS_MIN=16; VOLSTEPS_MAX=150
volsteps_valid() { case "$1" in ""|*[!0-9]*) return 1 ;; esac; [ "$1" -ge "$VOLSTEPS_MIN" ] && [ "$1" -le "$VOLSTEPS_MAX" ]; }
volsteps_get() { _v=$(cat "$BP_STATE/volsteps" 2>/dev/null); volsteps_valid "$_v" && echo "$_v"; }
# "<volume> <max>" out of "cmd media_session volume --get" text ("volume is 7 in range [0..15]"); prints nothing if the text is not in that form
vol_parse() { sed -n 's/.*volume is \([0-9][0-9]*\) in range \[[0-9]*\.\.\([0-9][0-9]*\)\].*/\1 \2/p' | head -n 1; }
media_vol() { cmd media_session volume --stream 3 --get 2>/dev/null | vol_parse; }

# ---- per-output profiles (bprate profiles on): each output gets its own mode and bit depth ----
profiles_on() { [ -f "$BP_STATE/profiles" ]; }
valid_mode() {
  case "$1" in offload|offload-hifi-playback|offload-direct|offload-safer|bypass-offload|bypass-offload-safer|legacy|safe|safest|safest-auto|usb-only) return 0 ;; *) return 1 ;; esac
}
valid_bits() { case "$1" in 16|24|32|float) return 0 ;; *) return 1 ;; esac; }
valid_out() { case "$1" in usb|jack|bt|other) return 0 ;; *) return 1 ;; esac; }
dump_policy() { if [ -n "$POLICY_DUMP_FILE" ]; then cat "$POLICY_DUMP_FILE"; else dumpsys media.audio_policy 2>/dev/null; fi; }
# Which output is in use: usb (a USB audio card is present), bt (a Bluetooth media/LE/hearing-aid device is listed as an available output device),
# jack (a wired headset/headphone is listed) or other (the speaker). Bluetooth wins over the jack. It has its own profile ("bt"), but nothing is followed on it. Prints nothing if the policy dump could not be read, so a restarting audio server never counts as "unplugged".
out_kind() {
  [ -n "$(usb_card)" ] && { echo usb; return; }
  dump_policy | awkc '
    /Available output devices/ { on = 1; seen = 1; next }
    /Available input devices/ { on = 0 }
    on && /\{AUDIO_DEVICE_OUT_(BLUETOOTH_A2DP|BLE_|HEARING_AID)/ { b = 1 }
    on && /\{AUDIO_DEVICE_OUT_WIRED_HEAD(SET|PHONE)/ { j = 1 }
    END { if (seen) print (b ? "bt" : (j ? "jack" : "other")) }'
}
# Saved profile of an output as "mode:bits", or nothing
prof_get() { valid_out "$1" && cat "$BP_STATE/prof_$1" 2>/dev/null; }
# prof_set <usb|jack|bt|other> <mode> [bits]; bits default to the current bit depth
prof_set() {
  valid_out "$1" || return 1; valid_mode "$2" || return 1
  _pb=${3:-$(sr_bits)}; valid_bits "$_pb" || return 1
  echo "$2:$_pb" > "$BP_STATE/prof_$1"
}
# What bpfollow should apply now for output <kind>: prints "mode:bits" only when the output has a profile that differs from what is in effect
prof_pending() {
  _p=$(prof_get "$1"); [ -n "$_p" ] || return 0
  [ "$_p" = "$(sr_flags | sed 's/^--//'):$(sr_bits)" ] || echo "$_p"
}

dump_af() { if [ -n "$TRACK_DUMP_FILE" ]; then cat "$TRACK_DUMP_FILE"; else dumpsys media.audio_flinger 2>/dev/null; fi; }

# Prints the source rate of the active track(s) on the USB output thread, only if exactly one distinct rate.
track_rate() {
  dump_af | awkc -v re="$(out_re)" '
  BEGIN { split("8000 11025 12000 16000 22050 24000 32000 44100 48000 88200 96000 176400 192000 352800 384000", a, " "); for (i in a) known[a[i]] = 1 }
  /^(Output|Playback|Direct|Offload|MMAP)[A-Za-z ]*thread/ { inusb = 0 }
  $0 ~ re && /Output device/ { inusb = 1 }
  inusb && ($3 == "yes" || $2 == "yes") { for (i = 8; i <= NF; i++) if ($i in known) { seen[$i] = 1; break } }
  END { n = 0; for (r in seen) { n++; rate = r }; if (n == 1) print rate }'
}

# rate_supported <rate> <stream0 file>
rate_supported() {
  grep "Rates:" "$2" 2>/dev/null | awkc -v r="$1" '
    { s = $0; gsub(/[^0-9 ]/, " ", s); n = split(s, t, " ")
      if ($0 ~ /continuous/) { if (n >= 2 && r + 0 >= t[1] + 0 && r + 0 <= t[2] + 0) ok = 1 }
      else for (i = 1; i <= n; i++) if (t[i] == r) ok = 1 }
    END { exit ok ? 0 : 1 }'
}

# pick_rate <track rate> <stream0 file>: same rate if the DAC has it, else x2/x4/x8 multiple (the DAC's own rate list decides; the extended-rates switch is for the jack only)
pick_rate() {
  for m in 1 2 4 8; do
    c=$(( $1 * m ))
    case $c in
      44100|48000|88200|96000|176400|192000|352800|384000)
        rate_supported "$c" "$2" && { echo "$c"; return; } ;;
    esac
  done
}

# Prints "rate=<Hz> format=<HAL format> flags=<flags>" for every AudioFlinger output thread routed to USB
usb_thread_info() {
  dump_af | awkc -v re="$(out_re)" '
  function flush() { if (blk ~ re && r != "") print "thread=" nm " rate=" r " format=" f " flags=" fl; blk=""; r=""; f=""; fl="" }
  /^Output thread/ { flush(); nm=$0; sub(/.*name /,"",nm); sub(/,.*/,"",nm) }
  { blk = blk $0 }
  /^  Sample rate:/ { r=$3 }
  /^  HAL format:/ { f=$4 }
  /^  AudioStreamOut:/ { fl=$0; sub(/.*flags /,"",fl) }
  END { flush() }'
}

# Raw track-table rows (header + rows) of every AudioFlinger output thread routed to USB; shows rate, gain (G/L/R dB) per track
usb_tracks() {
  dump_af | awkc -v re="$(out_re)" '
  function flush() { if (blk ~ re && rows != "") print "[" nm "]\n" rows; blk=""; rows=""; intab=0 }
  /^Output thread/ { flush(); nm=$0; sub(/.*name /,"",nm); sub(/,.*/,"",nm) }
  { blk = blk $0 }
  /Type +Id +Active/ { intab=1; hdr=$0; sub(/^ +/,"",hdr); rows = rows "  " substr(hdr,1,200) "\n"; next }
  intab && NF == 0 { intab=0 }
  intab && /[0-9]/ { r=$0; sub(/^ +/,"",r); rows = rows "  " substr(r,1,200) "\n" }
  END { flush() }'
}

# ================= v0.7: single-dump probe, status line, faster switching =================
# One dumpsys -> one line: thr= mrate= mfmt= active= trate= tfmt= tgain= tcount=   (best USB thread: active track > not in standby > 32-bit)
af_probe() {
  dump_af | awkc -v re="$(out_re)" '
  function flush(   sc) {
    if (inusb) {
      sc = (nact > 0) * 100 + (stby == "no") * 10 + (mf ~ /32/)
      if (sc > best) { best = sc; out = "thr=" nm " dev=" (jk ? "jack" : "usb") " mrate=" mr " mfmt=" mf " busy=" (stby == "no" ? 1 : 0) " active=" (nact > 0 ? 1 : 0) " trate=" trt " tfmt=" tft " tgain=" tg " tpvol=" tpv " tcount=" nact }
    }
    inusb = 0; jk = 0; nm = ""; mr = ""; mf = ""; stby = ""; nact = 0; trt = "-"; tft = "-"; tg = "-"; tpv = "-"; intab = 0
  }
  BEGIN { best = -1; out = "none"; trt = "-"; tft = "-"; tg = "-"; tpv = "-"
          split("8000 11025 12000 16000 22050 24000 32000 44100 48000 88200 96000 176400 192000 352800 384000", a, " "); for (i in a) known[a[i]] = 1 }
  /^Output thread/ { flush(); expect = 0; nm = $0; sub(/.*name /, "", nm); sub(/,.*/, "", nm); next }
  /Tracks of which/ { expect = 1; next }
  /^  Standby:/ && stby == "" { stby = $2 }
  /^  Sample rate:/ { mr = $3 }
  /^  HAL format:/ { mf = $4; gsub(/[()]/, "", mf) }
  /Output devices/ && $0 ~ re { inusb = 1; if ($0 ~ /WIRED_HEAD/) jk = 1 }
  expect && /Active/ { expect = 0; intab = 1; next }
  intab && NF == 0 { intab = 0; next }
  intab && inusb {
    # Row layout (Android 16): [Type may be blank] Id Active Client(pid/ uid) Session PortId S Flags Format ChnMask SRate ST Usg CT G L R VS PortVol ...
    ai = 0; for (i = 1; i <= 4 && i <= NF; i++) if ($i == "yes" || $i == "no") { ai = i; break }
    if (!ai || $ai != "yes") next
    c = ai + 1; if ($c ~ /\/$/) c = ai + 2
    ri = c + 7
    if (!($ri in known)) { ri = c + 6; fi = c + 4 } else { fi = c + 5 }
    if (!($ri in known)) { ri = 0; for (i = c; i <= NF; i++) if ($i in known) { ri = i; break }; fi = 0 }
    if (!ri) next
    r = $ri; f = (fi ? $fi : "-"); gd = $(ri + 4); pv = $(ri + 8)
    nact++
    if (trt == "-") { trt = r; tft = f; tg = gd; tpv = pv } else if (trt != r) trt = "multi"
  }
  END { flush(); print out }'
}

load_probe() { thr=; dev=; mrate=; mfmt=; busy=0; active=0; trate=-; tfmt=-; tgain=-; tpvol=-; tcount=0
  for kv in $(af_probe); do
    case "$kv" in
      *=*) _v=${kv#*=}
           # only plain tokens are assigned: the values come from dumpsys text, never run it as shell
           case "$_v" in *[!A-Za-z0-9._+-]*) continue ;; esac
           case "${kv%%=*}" in thr|dev|mrate|mfmt|busy|active|trate|tfmt|tgain|tpvol|tcount) eval "${kv%%=*}='$_v'" ;; esac ;;
    esac
  done; }

# bit depth number from a HAL/AudioFlinger format name or hex code
bits_num() {
  case "$1" in
    *PCM_16_BIT*) echo 16 ;; *PCM_24_BIT_PACKED*|*PCM_8_24_BIT*) echo 24 ;; *PCM_32_BIT*|*PCM_FLOAT*) echo 32 ;;
    *) case "$(echo "$1" | sed 's/^0x//; s/^0*//')" in 1) echo 16 ;; 3|5) echo 32 ;; 4|6) echo 24 ;; *) echo 0 ;; esac ;;
  esac
}
bits_label() {
  case "$1" in
    *PCM_FLOAT*) echo "32-bit float" ;;
    *PCM_8_24_BIT*) echo "24-bit (8.24)" ;;
    *) b=$(bits_num "$1"); [ "$b" = 0 ] && echo "unknown fmt $1" || echo "${b}-bit" ;;
  esac
  case "$1" in 5|0x5|00000005) ;; esac
}
khz() { awkc -v r="$1" 'BEGIN { printf "%g kHz", r / 1000 }'; }
kbps() { echo $(( $1 * $2 * 2 / 1000 )); }

# Human status line from the current probe (call load_probe first)
status_line() {
  [ "$BP_KIND" = bt ] && { _w=""; [ "$(sr_flags)" = --safest ] && _w=" | safest does not play on Bluetooth: set a Bluetooth profile"; echo "Bluetooth output | mode $(sr_flags) | nothing to follow$_w"; return; }
  [ "$BP_KIND" = other ] && { echo "Speaker/other output | mode $(sr_flags) | nothing to follow"; return; }
  [ "$thr" = "" ] && { if jack_on; then echo "No USB or jack output thread (nothing routed)"; else echo "No USB output thread (DAC not routed/connected)"; fi; return; }
  mb=$(bits_num "$mfmt")
  m="Mixer $(khz "$mrate") / ${mb}-bit container ($(kbps "$mrate" "$mb") kbps)"
  if [ "$active" != 1 ]; then
    if [ "$busy" = 1 ]; then echo "$m | playing, but source track not parsed (run: bpdump)"; else echo "$m | idle (no active track)"; fi
    return
  fi
  if [ "$trate" = multi ]; then echo "$m | several tracks at different rates (system sound mixing)"; return; fi
  tb=$(bits_num "$tfmt"); tl=$(bits_label "$tfmt"); [ "$tfmt" = - ] && { tb=0; tl="?"; }
  s="Source $(khz "$trate") / $tl ($([ "$tb" -gt 0 ] && kbps "$trate" "$tb" || echo ?) kbps)"
  v="rate-matched"; [ "$trate" != "$mrate" ] && v="RESAMPLED $(khz "$trate")->$(khz "$mrate")"
  # below-max volume is applied digitally by the mixer. On a USB DAC the advice is to use max; on the 3.5 mm jack nobody should listen at max
  gn="gain ${tgain} dB"; case "$tgain" in 0|0.0|0.00|-) ;; *) if [ "$dev" = jack ]; then v="$v, volume ${tgain} dB (normal on the jack: keep it at a comfortable level)"; else v="$v, VOLUME ${tgain} dB: set media volume to MAX"; fi ;; esac
  case "$tfmt" in *5|*FLOAT*) v="$v, float source" ;; esac
  echo "$m | $s | $gn | $v"
}

# rewrite overlay for rate $1 from pristine copies and restart audioserver
# --- v0.10: backend mode ----------------------------------------------------
# The USB policy rewrite is done by the bundled, unmodified USB_SampleRate_Changer (zyhk, AGPL-3.0) in $SR_DIR.
SR_DIR=${BP_SRDIR:-$BP_MODDIR/usbsrc}
sr_flags() { f=$(cat "$BP_STATE/sr_flags" 2>/dev/null); echo "${f:---bypass-offload-safer}"; }
sr_bits()  { b=$(cat "$BP_STATE/sr_bits" 2>/dev/null); echo "${b:-32}"; }
# Run it in a clean environment (no busybox/Termux PATH) and, when this shell is not in init's mount namespace,
# inside it, because the script's "mount --bind" has to be global.
sr_run() {
  if [ -n "$BP_SR_CMD" ]; then $BP_SR_CMD "$@"; return $?; fi
  [ -f "$SR_DIR/USB_SampleRate_Changer.sh" ] || { echo "bundled USB_SampleRate_Changer not found in $SR_DIR" >&2; return 1; }
  _P=${BP_SR_PATH:-/system/bin:/system/xbin:/vendor/bin}; _SH=${BP_SH:-/system/bin/sh}
  _W=${BP_SRWRAP:-$BP_MODDIR/sr_wrap.sh}
  if { [ -n "$BP_FORCE_NS" ] || [ "$(readlink /proc/self/ns/mnt 2>/dev/null)" != "$(readlink /proc/1/ns/mnt 2>/dev/null)" ]; } \
     && [ -f "$_W" ] && env -i PATH=$_P nsenter -t 1 -m true >/dev/null 2>&1; then
    # no dash-prefixed argument may follow nsenter: pass the backend's arguments through the environment
    env -i PATH=$_P SR_DIR="$SR_DIR" SR_ARGS="$*" BP_SH="$_SH" nsenter -t 1 -m "$_SH" "$_W"
  else
    env -i PATH=$_P "$_SH" "$SR_DIR/USB_SampleRate_Changer.sh" "$@"
  fi
}
pause_delay() { d=$(cat "$BP_STATE/pause_delay" 2>/dev/null); echo "${d:-1.5}"; }
# true once the audio policy lists a USB output again, i.e. playback can resume on the DAC. Handles the Android 11 layout ("- type: AUDIO_DEVICE_OUT_USB_HEADSET")
# and the newer "{AUDIO_DEVICE_OUT_USB_HEADSET, ...}" one. The USB mixer thread is not a usable sign: it may only open after playback starts.
dac_listed() {
  dump_policy | awkc '
    /Available output devices/ { on = 1; next }
    /Available input devices/ { on = 0 }
    on && /AUDIO_DEVICE_OUT_USB_(DEVICE|HEADSET)/ { f = 1 }
    END { exit !f }'
}
# Wait before resuming playback after a switch and print what was waited for. "auto": until the DAC is listed (at most about 6 s); a number: that many seconds.
resume_wait() {
  _rd=$(pause_delay)
  if [ "$_rd" != auto ]; then nap "$_rd"; echo "after $_rd s"; return; fi
  if [ -z "$(usb_card)" ]; then nap 1.5; echo "after 1.5 s (no USB DAC to wait for)"; return; fi
  _rn=0; while [ $_rn -lt 60 ]; do dac_listed && { echo "when the DAC was listed"; return; }; nap 0.1; _rn=$((_rn+1)); done
  echo "without the DAC being listed (timeout)"
}
# The pause setting as text for messages: "1.5 s", or "auto" (resume when the DAC is listed again)
pause_text() { case "$(pause_delay)" in auto) echo "auto: until the DAC is back" ;; *) echo "$(pause_delay) s" ;; esac; }
# true if this shell's read takes a timeout (-t). Android's mksh and busybox ash do; a strictly POSIX sh does not, and bprate events then keeps polling.
read_t_ok() { ( read -r -t 1 _rt < /dev/null ) 2>/dev/null; [ $? -le 1 ]; }
# true for a log line that means a player opened a new audio track (bprate events on)
track_event() { case "$1" in *"notificationFrames to"*) return 0 ;; *) return 1 ;; esac; }
# Send a transport command to the active media session: pause|play (falls back to a media key event).
media_cmd() {
  case "$1" in pause) _k=127 ;; play) _k=126 ;; *) return 1 ;; esac
  cmd media_session dispatch "$1" >/dev/null 2>&1 || input keyevent "$_k" >/dev/null 2>&1
}
# Apply <rate>: the script regenerates the policy, bind-mounts it and restarts audioserver itself.
apply_rate() {
  if [ -f "$BP_STATE/drc" ]; then sr_run "$(sr_flags)" --drc "$1" "$(sr_bits)"; else sr_run "$(sr_flags)" "$1" "$(sr_bits)"; fi
  _rc=$?; [ "$_rc" -eq 0 ] || return "$_rc"
  echo "$1" > "$BP_STATE/rate"
}

# Milliseconds from a clock that never steps: /proc/uptime. The wall clock jumps by a few seconds after an audio server restart on some phones,
# which gave negative "restart" times in the follow log.
now_ms() {
  if read -r _up _ < /proc/uptime 2>/dev/null && [ -n "$_up" ]; then
    _f=${_up#*.}; case "$_f" in 0?) _f=${_f#0} ;; esac
    echo $(( ${_up%.*} * 1000 + ${_f:-0} * 10 )); return
  fi
  t=$(date +%s%N 2>/dev/null); case "$t" in *N*|"") echo $(( $(date +%s) * 1000 )) ;; *) echo $(( t / 1000000 )) ;; esac
}
nap() { sleep "$1" 2>/dev/null || sleep 1; }

# true if the file already carries our edits (single-line hifi_playback with a profile)
looks_patched() { grep -q 'name="hifi_playback"[^>]*><profile' "$1" 2>/dev/null; }

# Names of effects that are ENABLED on any output (these alter the signal)
active_effects() {
  { if [ -n "$POLICY_DUMP_FILE" ]; then cat "$POLICY_DUMP_FILE"; else dumpsys media.audio_policy 2>/dev/null; fi; } | awkc '
    /Music Effect\?/ && /; Enabled;/ { n = $0; sub(/^[^"]*"/, "", n); sub(/".*/, "", n); print n }' | sort -u | tr '\n' ',' | sed 's/,$//'
}

# Remove pid/uid pairs and kernel pointers from text destined for public issues
sanitize_report() { sed -E 's#[0-9]+/ *[0-9]+#<pid>/<uid>#g; s#0x[0-9a-f]{8,}#<ptr>#g'; }

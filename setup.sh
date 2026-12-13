#!/bin/bash
# Pixel 6 wall display — adb setup, run on the Mac.
#
#   ./setup.sh                 full setup (safe to re-run)
#   ./setup.sh serve           just start the local web server + adb reverse, open the page
#   ./setup.sh open 'URL'      open a URL in Chrome on the phone (e.g. with #settings)
#   ./setup.sh shot NAME       save a phone screenshot to shots/NAME.png
#   ./setup.sh camera          show which apps currently hold a camera
#   ./setup.sh check-ipwebcam [user] [pass]   test IP Webcam's motion API from the page's point of view
#   ./setup.sh check           test: goes black, wakes on motion, stays on past 5 minutes (~8 min)
#   ./setup.sh diag           collect diagnostics (stay-awake, admin policies, camera, battery)
#   ./setup.sh stop            stop the local web server
#
# Everything is logged to setup-log.txt — send that file (and shots/) back to Claude.

# ---------------- settings ----------------
PORT=8000
BRIGHTNESS=10          # 1–255. Low is kinder to the OLED; the page also dims itself.
ROTATION=1             # 0 = portrait, 1 = landscape (USB port on the right), 3 = landscape (USB port on the left)
URL="http://localhost:${PORT}/"
CHROME=com.android.chrome
# ------------------------------------------

cd "$(dirname "$0")" || exit 1
DIR="$(pwd)"
mkdir -p shots
LOG="$DIR/setup-log.txt"
exec > >(tee -a "$LOG") 2>&1

bold(){ printf '\n\033[1m== %s\033[0m\n' "$*"; }
phone(){ printf '\n\033[1;33m>>> ON THE PHONE: %s\033[0m\n' "$*"; }
ok(){ printf '   ok: %s\n' "$*"; }
warn(){ printf '\033[31m   !! %s\033[0m\n' "$*"; }
pause(){ read -r -p "    Press Enter when done… " _ </dev/tty; }

echo; echo "################ $(date) — setup.sh $* ################"

# ---------- find adb ----------
ADB="$(command -v adb)"
for c in "$HOME/platform-tools/adb" "$HOME/Downloads/platform-tools/adb" "$HOME/Library/Android/sdk/platform-tools/adb" /opt/homebrew/bin/adb /usr/local/bin/adb; do
  [ -z "$ADB" ] && [ -x "$c" ] && ADB="$c"
done
if [ -z "$ADB" ]; then
  warn "adb not found. Install it one of these ways, then re-run:"
  echo "     a) Homebrew:  brew install --cask android-platform-tools"
  echo "     b) No Homebrew: download 'SDK Platform-Tools for Mac' from"
  echo "        https://developer.android.com/tools/releases/platform-tools"
  echo "        and unzip it into your home folder (so ~/platform-tools/adb exists)."
  echo "        First run: macOS may block it — System Settings → Privacy & Security → 'Allow Anyway'."
  exit 1
fi
A(){ "$ADB" "$@"; }
S(){ "$ADB" shell "$@" | tr -d '\r'; }

shot(){
  local name="${1:-shot}"; local f="shots/$(date +%H%M%S)-$name.png"
  A exec-out screencap -p > "$f" 2>/dev/null && [ -s "$f" ] && ok "screenshot → $f" || warn "screenshot failed"
}

check_device(){
  bold "Checking the phone is connected"
  A start-server >/dev/null 2>&1
  local st; st="$(A get-state 2>&1)"
  if echo "$st" | grep -q unauthorized; then
    phone "unlock the phone and tap 'Allow' on 'Allow USB debugging?' (tick 'Always allow from this computer')."
    pause; st="$(A get-state 2>&1)"
  fi
  if [ "$st" != "device" ]; then
    A devices -l
    warn "Phone not visible to adb (state: $st)."
    echo "     Check: USB cable is a data cable; Developer options → USB debugging is ON;"
    echo "     on the Mac, if asked 'Allow accessory to connect?', click Allow; then re-run."
    exit 1
  fi
  A devices -l
  ok "model: $(S getprop ro.product.model)   Android $(S getprop ro.build.version.release) (SDK $(S getprop ro.build.version.sdk))"
  ok "Chrome: $(S dumpsys package $CHROME | grep -m1 versionName | sed 's/ *versionName=//')"
}

server_up(){ curl -s -o /dev/null -m 2 "http://127.0.0.1:${PORT}/index.html"; }
start_server(){
  bold "Local web server on port $PORT"
  if server_up; then ok "already running"; else
    command -v python3 >/dev/null || { warn "python3 missing — run: xcode-select --install"; exit 1; }
    nohup python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$DIR" > "$DIR/server.log" 2>&1 &
    echo $! > "$DIR/.server.pid"
    for _ in 1 2 3 4 5 6 7 8 9 10; do server_up && break; sleep 1; done   # first start can take a few seconds
    server_up && ok "started (pid $(cat "$DIR/.server.pid"), log: server.log)" || { warn "server did not start — see server.log"; exit 1; }
  fi
  bold "adb reverse (phone localhost:$PORT → Mac localhost:$PORT)"
  A reverse tcp:$PORT tcp:$PORT && A reverse --list
}

wake_and_unlock_check(){
  S input keyevent KEYCODE_WAKEUP
  sleep 1
  if S dumpsys window | grep -qE 'mDreamingLockscreen=true|isKeyguardShowing=true|mShowingLockscreen=true'; then
    phone "unlock the phone (swipe / PIN) so Chrome can open."
    pause
  fi
}

find_app(){
  # The installed Wall Display app is a Chrome "WebAPK" whose intent filter covers localhost
  local p
  for p in $(S pm list packages | grep -o 'org.chromium.webapk[^ ]*'); do
    if S dumpsys package "$p" | grep -qi 'localhost'; then echo "$p"; return; fi
  done
}
launch(){
  local url="${1:-$URL}" name="${2:-launch}" app
  bold "Opening $url"
  wake_and_unlock_check
  app="$(find_app)"
  # whole command quoted so '&' in the URL survives the phone's shell
  if [ -n "$app" ]; then
    ok "in the installed app ($app)"
    A shell "am start -a android.intent.action.VIEW -d '$url' -p $app" >/dev/null
  else
    echo "   (installed app not found — opening in a Chrome tab; reusing the same tab each time)"
    # application_id makes Chrome reuse one tab instead of opening a new one per launch
    A shell "am start -a android.intent.action.VIEW -d '$url' -n $CHROME/com.google.android.apps.chrome.Main --es com.android.browser.application_id wall-display" >/dev/null
  fi
  sleep 6; shot "$name"
}

awake(){ S dumpsys power | grep -o 'mWakefulness=[A-Za-z]*' | head -1; }

check(){
  check_device
  start_server
  bold "TEST 1 — goes black, wakes on motion (test settings: no active hours, 30 s wake)"
  launch "${URL}?debug=1&ACTIVE_HOURS=%5B%5D&MOTION_WAKE_MIN=0.5" test-start
  phone "point the phone at the room, then STAY OUT OF VIEW and keep still for 45 seconds. Press Enter to start the timer."
  pause; sleep 45; shot should-be-black
  phone "now WAVE A HAND in front of the phone, then press Enter."
  pause; sleep 2; shot should-be-awake
  bold "TEST 2 — screen stays on past the 5-minute work-policy limit (normal settings, ~6 minutes)"
  launch "${URL}?debug=1" test-normal
  echo "   Don't touch the phone. Checking once a minute…"
  local i
  for i in 1 2 3 4 5 6; do sleep 60; echo "   minute $i: $(awake)"; done
  shot after-6-min
  S dumpsys power | grep -iE 'SCREEN_BRIGHT|FULL_WAKE|keep.?screen' | head -5
  bold "Done — send setup-log.txt and the new shots/ to Claude"
  launch "$URL" final
}

camera_users(){
  bold "Apps holding a camera right now"
  S dumpsys media.camera | grep -iE 'Camera ID|Client package|Device is open|PID' | head -30
}

full_setup(){
  check_device

  bold "Keep screen on while charging (AC + USB + wireless)"
  S settings put global stay_on_while_plugged_in 7
  ok "stay_on_while_plugged_in = $(S settings get global stay_on_while_plugged_in)"

  bold "Low fixed brightness"
  S settings put system screen_brightness_mode 0
  S settings put system screen_brightness "$BRIGHTNESS"
  ok "auto-brightness = $(S settings get system screen_brightness_mode) (0 = off), brightness = $(S settings get system screen_brightness)/255"

  bold "Lock rotation"
  S settings put system accelerometer_rotation 0
  S settings put system user_rotation "$ROTATION"
  ok "user_rotation = $(S settings get system user_rotation)"

  bold "Camera permission for Chrome"
  S pm grant $CHROME android.permission.CAMERA
  S dumpsys package $CHROME | grep -m1 'android.permission.CAMERA: granted' >/dev/null && ok "granted" || warn "could not confirm — Chrome will ask instead"

  bold "Exempt apps from battery optimisation (keeps them running)"
  for p in $CHROME com.pas.webcam com.tailscale.ipn; do
    if S pm path "$p" | grep -q package:; then S dumpsys deviceidle whitelist +"$p" >/dev/null; ok "$p"; else echo "   (not installed yet: $p)"; fi
  done

  start_server
  launch

  phone "Chrome shows the display. If it asks 'Use your camera?' tap ALLOW (choose 'Allow on every visit' / 'Always' if offered)."
  echo "    Then tap the screen once (that also makes it full-screen) and triple-tap to see the debug panel:"
  echo "    it should say 'motion: camera · camera on'. Wave a hand: the 'level' bar should jump."
  pause
  shot after-allow
  camera_users

  bold "Power state"
  S dumpsys power | grep -E 'mWakefulness=|mStayOn=|mScreenBrightnessSetting|mIsPowered=' | head

  phone "Install as an app: Chrome ⋮ menu → 'Add to home screen' → 'Install'. Then open 'Wall Display' from the home screen."
  echo "    (Installed, it runs full-screen with no address bar.)"
  pause
  shot installed

  bold "Done"
  echo "   Send these back to Claude: setup-log.txt and the shots/ folder."
  echo "   The web server keeps running in the background. Stop it with: ./setup.sh stop"
}

check_ipwebcam(){
  check_device
  local user="$1" pass="$2" auth=()
  [ -n "$user" ] && auth=(-u "$user:$pass")
  bold "IP Webcam check (via adb forward tcp:8080)"
  A forward tcp:8080 tcp:8080
  echo "-- plain request:"
  curl -s -m 5 -D - -o /tmp/ipw.json "${auth[@]}" "http://127.0.0.1:8080/sensors.json?sense=motion_active" | head -15
  echo "-- body:"; head -c 400 /tmp/ipw.json; echo
  echo "-- as the page would ask (Origin + preflight):"
  curl -s -m 5 -D - -o /dev/null -X OPTIONS -H "Origin: http://localhost:${PORT}" \
       -H "Access-Control-Request-Method: GET" -H "Access-Control-Request-Headers: authorization" \
       "http://127.0.0.1:8080/sensors.json?sense=motion_active" | head -15
  curl -s -m 5 -D - -o /dev/null "${auth[@]}" -H "Origin: http://localhost:${PORT}" \
       "http://127.0.0.1:8080/sensors.json?sense=motion_active" | grep -i 'access-control' || warn "no Access-Control-Allow-Origin header (page can't read it directly)"
  A forward --remove tcp:8080 2>/dev/null
  camera_users
}

diag(){
  check_device
  bold "Stay-awake diagnosis"
  S dumpsys power | grep -iE 'mStayOn|mStayOnWhilePluggedInSetting|MaximumScreenOffTimeout|mScreenOffTimeoutSetting|mIsPowered|mPlugType|mWakefulness=' | head -20
  S settings get global stay_on_while_plugged_in | sed 's/^/   stay_on_while_plugged_in = /'
  bold "Device management (work profile / admin policies)"
  S dumpsys device_policy | grep -iE 'Device Owner|Profile Owner|maximumTimeToLock|admin=' | head -20
  S pm list users | tr -d '\r'
  bold "Battery / charging"
  S dumpsys battery | grep -iE 'AC powered|USB powered|level|temperature|status' | head
  bold "Installed web apps (WebAPKs)"
  S pm list packages | grep -i webapk || echo "   none found"
  camera_users
}

case "${1:-}" in
  diag)            diag ;;
  "")              full_setup ;;
  serve)           check_device; start_server; launch ;;
  open)            check_device; launch "${2:-$URL}" open ;;
  check)           check ;;
  shot)            check_device >/dev/null; shot "${2:-manual}" ;;
  camera)          check_device >/dev/null; camera_users ;;
  check-ipwebcam)  check_ipwebcam "$2" "$3" ;;
  stop)            [ -f .server.pid ] && kill "$(cat .server.pid)" 2>/dev/null && rm -f .server.pid && echo "server stopped" || echo "no server pid file" ;;
  *)               sed -n '2,12p' "$0" ;;
esac

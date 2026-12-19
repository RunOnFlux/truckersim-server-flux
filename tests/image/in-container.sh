#!/bin/bash
# shellcheck disable=SC2016  # wait_for conditions are single-quoted and eval-ed later, on purpose
# Runs INSIDE the image (tests/test-image.sh). tests/ is mounted at /t and scripts/ at /s.
set -uo pipefail
export LC_ALL=C

pass=0
fail=0
check() { # description, expected, actual
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n  expected: [%s]\n  actual:   [%s]\n' "$1" "$2" "$3"
  fi
}
status() { "$@" >/dev/null 2>&1; echo $?; }
wait_for() {
  local _
  for _ in $(seq 1 $(($2 * 5))); do
    eval "$1" && return 0
    sleep 0.2
  done
  return 1
}

for tool in steamcmd python3 pgrep pkill; do
  check "${tool} is installed" "0" "$(status command -v "${tool}")"
done
for lib in libatomic.so.1 libX11.so.6; do
  check "${lib} is installed" "0" "$(status bash -c "ldconfig -p | grep -q ${lib}")"
done
check "flux-scs is on the PATH" "0" "$(status command -v flux-scs)"
check "the base-map packages, both games" "4" "$(find /opt/flux/default_packages -name 'server_packages.*' | wc -l)"
check "the image's scripts are the repository's" "0" "$(status diff -r --exclude=__pycache__ --exclude=default_packages /s /opt/flux)"
check "the unit tests pass with the image's Python" "0" "$(status bash -c 'cd /tmp && rm -rf repo && mkdir repo && cp -r /s repo/scripts && cp -r /t repo/tests && cp -r /opt/flux/default_packages repo/ && cd repo && ./tests/test-flux.sh')"

# A stand-in server for either game: needs XDG_DATA_HOME, its config and packages, logs a session
# and a driver, and stops on SIGINT. With /tmp/standin-drop present it logs "Steam disconnected"
# and ends at once, as SCS's server does when Steam drops it.
cat >/usr/local/bin/steamcmd <<'STUB'
#!/bin/bash
dir="" app=""
while [ $# -gt 0 ]; do
  [ "$1" = "+force_install_dir" ] && dir="$2"
  [ "$1" = "+app_update" ] && app="$2"
  shift
done
[ -n "${dir}" ] || exit 0
echo "${app}" >>/tmp/steamcmd-calls
# Like SteamCMD: an installed build is updated from its manifest in the depot cache; without it the
# manifest is asked of Steam, which refuses any build but the public one (/tmp/standin-build).
acf="${dir}/steamapps/appmanifest_${app}.acf"
steam="${HOME}/.local/share/Steam"
public="$(cat /tmp/standin-build 2>/dev/null || echo 100)"
installed="$(awk -F'"' '$2 == "buildid" { print $4 }' "${acf}" 2>/dev/null)"
if [ -n "${installed}" ] && [ "${installed}" != "${public}" ] && [ ! -f "${steam}/depotcache/$((app + 1))_${installed}.manifest" ]; then
  mkdir -p "${steam}/logs"
  echo "[now] CDepotDownloadMgr::BYldRequestDepotManifest(App: ${app}, Depot: $((app + 1)), Manifest: ${installed}, branch: ): Failed to get manifest request code, 'Access Denied'" >>"${steam}/logs/content_log.txt"
  echo "Error! App '${app}' state is 0x6 after update job."
  exit 8
fi
mkdir -p "${dir}/bin/linux_x64" "${dir}/linux64" "${dir}/steamapps" "${steam}/depotcache"
printf '"AppState"\n{\n\t"buildid"\t\t"%s"\n}\n' "${public}" >"${acf}"
: >"${steam}/depotcache/$((app + 1))_${public}.manifest"
for game in "eurotrucks2_server:Euro Truck Simulator 2" "amtrucks_server:American Truck Simulator"; do
  bin="${game%%:*}" folder="${game#*:}"
  # Python, not bash: the server is started in the background, where a shell ignores SIGINT and
  # cannot trap it; the real server sets its own handler, as Python does.
  cat >"${dir}/bin/linux_x64/${bin}" <<GAME
#!/bin/bash
exec -a ./${bin} python3 - "\$@" <<'PY'
import os, signal, sys, time
home = os.path.join(os.environ["XDG_DATA_HOME"], "${folder}")
log = os.path.join(home, "server.log.txt")
if not (os.path.exists(os.path.join(home, "server_config.sii")) and os.path.exists(os.path.join(home, "server_packages.sii"))):
    open(log, "a").write("no config\n"); sys.exit(1)
if '"dlc' in open(os.path.join(home, "server_packages.sii")).read():
    open(log, "a").write("00:00:00.258 : <ERROR> [MP] Error: Failed to load server packages info.\n00:00:05.258 : quit\n"); sys.exit(0)
if os.path.exists("/tmp/standin-drop"):
    os.remove("/tmp/standin-drop")
    open(log, "a").write("00:00:01.000 : [MP] Steam disconnected\n"); sys.exit(0)
def stop(*_):
    open(log, "a").write("stopped\n"); sys.exit(0)
signal.signal(signal.SIGINT, stop)
open(log, "a").write("00:00:01.000 : [MP] Session search id: 1234/101\n00:00:02.000 : [MP] Alice connected, client_id = 1 (a)\n")
while True:
    time.sleep(0.2)
PY
GAME
  chmod +x "${dir}/bin/linux_x64/${bin}"
done
STUB
chmod +x /usr/local/bin/steamcmd

state() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$1/flux/state.json" "$2" 2>/dev/null; }

# --- Euro Truck Simulator 2 ----------------------------------------------------------------------
data=/mnt/scs/data
ets2_home="${data}/Euro Truck Simulator 2"
export FLUX_RESTART_BACKOFF=1 FLUX_UPDATE_CHECK_MINUTES=0 SCS_LOBBY_NAME="Image Test"
/opt/flux/flux-entrypoint.sh >/tmp/entry.log 2>&1 &
entry=$!
check "the server comes up" "0" "$(status wait_for 'grep -q "\"running\"" ${data}/flux/state.json 2>/dev/null' 30)"
check "status reads the log" "Alice 1234/101" "$(flux-scs status | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["players"][0]["name"], d["searchId"])')"
check "the generation is in the state" "1" "$(state "${data}" generation)"
flux-scs set-settings '{"welcome": "Hello"}' >/dev/null
check "a saved setting is pending" "True" "$(flux-scs status | python3 -c 'import json,sys;print(json.load(sys.stdin)["pending"])')"
flux-scs restart >/dev/null
check "a panel restart is a new generation" "0" "$(status wait_for '[ "$(state ${data} generation)" = 2 ] && grep -q "\"running\"" ${data}/flux/state.json' 30)"
check "and applies the settings" "1" "$(grep -c 'welcome_message: "Hello"' "${ets2_home}/server_config.sii")"
check "the new run's log holds only the new run" "1" "$(grep -c 'Session search id' "${ets2_home}/server.log.txt")"
check "the previous run's log is kept aside" "0" "$(status wait_for 'ls /mnt/scs/server/flux-logs/game/*-server.log' 5)"
check "and not on the synced data volume" "1" "$(status test -e "${data}/flux/logs")"
check "not counted as a crash" "0" "$(grep -c 'restarts within' /tmp/entry.log)"
check "nothing pending after it" "False" "$(flux-scs status | python3 -c 'import json,sys;print(json.load(sys.stdin)["pending"])')"

# A restore, through the supervisor: the backup made before "Hello" was saved.
before="$(flux-scs backups | python3 -c 'import json,sys;print([b["name"] for b in json.load(sys.stdin)["backups"] if b["reason"]=="before a settings change"][0])')"
check "a restore restarts the server" "now" "$(flux-scs restore "${before}" | python3 -c 'import json,sys;print(json.load(sys.stdin)["appliesOn"])')"
check "onto the backup's settings" "0" "$(status wait_for '[ "$(state ${data} generation)" = 3 ] && grep -q "\"running\"" ${data}/flux/state.json' 30)"
check "the welcome message is the one before" "0" "$(grep -c 'welcome_message: "Hello"' "${ets2_home}/server_config.sii")"
check "after a safety backup" "0" "$(status bash -c 'flux-scs backups | grep -q pre-restore')"

# Steam dropping the server: waited out, never counted.
touch /tmp/standin-drop
flux-scs restart >/dev/null
check "Steam dropping the server is recognised" "0" "$(status wait_for 'grep -q "steam: Steam dropped the server" /tmp/entry.log' 20)"
check "and not counted as a crash" "0" "$(grep -c 'restarts within' /tmp/entry.log)"

kill -TERM "${entry}"
check "a stop ends the supervisor" "0" "$(status wait_for '! kill -0 ${entry} 2>/dev/null' 40)"
check "and says stopped" "stopped" "$(state "${data}" state)"
check "SteamCMD's depot cache is on the install volume" "/mnt/scs/server/flux-steam/depotcache" "$(readlink "${HOME}/.local/share/Steam/depotcache")"
check "with the installed build's manifest" "0" "$(status test -f "/mnt/scs/server/flux-steam/depotcache/1948161_100.manifest")"

# Packages the server cannot load (a hand-written .sii left on the volume): no crash loop, a
# message, and back as soon as the packages change.
sed -i 's#dlc_essential_list: 0#dlc_essential_list: 1\n dlc_essential_list[0]: "dlc_iberia"#' "${ets2_home}/server_packages.sii"
/opt/flux/flux-entrypoint.sh >/tmp/entry.log 2>&1 &
entry=$!
check "refused packages: the state says so" "0" "$(status wait_for '[ "$(state ${data} state)" = crashed ] && grep -q "server packages could not be loaded" ${data}/flux/state.json' 30)"
sleep 3
check "and it does not restart over and over" "1" "$(grep -c 'starting the server (generation' /tmp/entry.log)"
check "a panel restart while it waits is taken, not \"not running\"" "now" "$(flux-scs restart | python3 -c 'import json,sys;print(json.load(sys.stdin)["appliesOn"])')"
check "and the supervisor tries again" "0" "$(status wait_for '[ "$(grep -c "starting the server (generation" /tmp/entry.log)" -ge 2 ]' 30)"
check "then waits again on the same packages" "0" "$(status wait_for '[ "$(state ${data} state)" = crashed ]' 40)"
flux-scs reset-packages >/dev/null
check "back on the base map once the packages change" "0" "$(status wait_for 'grep -q "\"running\"" ${data}/flux/state.json' 30)"
kill -TERM "${entry}"
wait_for '! kill -0 ${entry} 2>/dev/null' 20

# --- American Truck Simulator --------------------------------------------------------------------
ats_data=/tmp/ats-data
SCS_GAME=ats FLUX_DATA_DIR="${ats_data}" FLUX_STATE_DIR="${ats_data}/flux" FLUX_SERVER_DIR=/tmp/ats-server \
  FLUX_UPDATE_TARGET="${ats_data}/flux/update-target" FLUX_UPDATE_FAILED="${ats_data}/flux/update-failed" \
  /opt/flux/flux-entrypoint.sh >/tmp/entry-ats.log 2>&1 &
entry=$!
check "ATS: the server comes up" "0" "$(status wait_for 'grep -q "\"running\"" ${ats_data}/flux/state.json 2>/dev/null' 30)"
check "ATS: in its own folder" "1" "$(grep -c '^ lobby_name: "Image Test"' "${ats_data}/American Truck Simulator/server_config.sii")"
check "ATS: on the USA base map, reported as the default" "/map/usa.mbd True" "$(SCS_GAME=ats FLUX_DATA_DIR=${ats_data} FLUX_STATE_DIR=${ats_data}/flux flux-scs status | python3 -c 'import json,sys;p=json.load(sys.stdin)["packages"];print(p["map"], p["default"])')"
check "ATS: the status says the game" "ats" "$(SCS_GAME=ats FLUX_DATA_DIR=${ats_data} FLUX_STATE_DIR=${ats_data}/flux flux-scs status | python3 -c 'import json,sys;print(json.load(sys.stdin)["game"])')"
kill -TERM "${entry}"
check "ATS: a stop ends the supervisor" "0" "$(status wait_for '! kill -0 ${entry} 2>/dev/null' 20)"

# --- A stop during the pause between failed Steam attempts ---------------------------------------
# SteamCMD fails at once and the game is not installed: the stop must end the container at once
# (stopped, exit 0), not after the 5 s pause, and no further attempt may start.
mv /usr/local/bin/steamcmd /usr/local/bin/steamcmd.real
rm -f /tmp/pause-calls
printf '#!/bin/bash\necho x >>/tmp/pause-calls\necho "Error! No connection"\nexit 8\n' >/usr/local/bin/steamcmd
chmod +x /usr/local/bin/steamcmd
pause_data=/tmp/pause-data
SCS_GAME=ets2 FLUX_DATA_DIR="${pause_data}" FLUX_STATE_DIR="${pause_data}/flux" FLUX_SERVER_DIR=/tmp/pause-server \
  FLUX_UPDATE_TARGET="${pause_data}/flux/update-target" FLUX_UPDATE_FAILED="${pause_data}/flux/update-failed" \
  /opt/flux/flux-entrypoint.sh >/tmp/entry-pause.log 2>&1 &
pause_pid=$!
check "a failed attempt is logged" "0" "$(status wait_for 'grep -q "steamcmd failed (attempt 1/5)" /tmp/entry-pause.log' 20)"
kill -TERM "${pause_pid}"
check "a stop during the pause ends the supervisor at once" "0" "$(status wait_for '! kill -0 ${pause_pid} 2>/dev/null' 3)"
wait "${pause_pid}"
check "with exit 0" "0" "$?"
check "and no next attempt starts (one steamcmd call only)" "1" "$(wc -l </tmp/pause-calls)"
check "and says stopped" "stopped" "$(state "${pause_data}" state)"
mv -f /usr/local/bin/steamcmd.real /usr/local/bin/steamcmd

# --- Steam updates: the depot cache lives on the install volume ----------------------------------
# One container start: until the server runs, then a stop. $1 = the log.
start_once() {
  /opt/flux/flux-entrypoint.sh >"$1" 2>&1 &
  local pid=$!
  wait_for 'grep -q "the server is up" '"$1" 40
  kill -TERM "${pid}"
  wait_for '! kill -0 '"${pid}"' 2>/dev/null' 20
}
build() { awk -F'"' '$2 == "buildid" { print $4 }' "$1" 2>/dev/null; }
srv=/mnt/scs/server
acf="${srv}/steamapps/appmanifest_1948160.acf"
# A new container (SteamCMD's own folder starts empty) and a new build on Steam.
rm -rf "${HOME}/.local/share/Steam/depotcache"
echo 200 >/tmp/standin-build
: >/tmp/steamcmd-calls
start_once /tmp/entry3.log
check "a new container updates from the kept cache" "200" "$(build "${acf}")"
check "in one SteamCMD call" "1" "$(wc -l </tmp/steamcmd-calls)"
# An install whose cache is gone: Steam refuses its manifest, and the update goes on without it.
rm -f "${srv}/flux-steam/depotcache"/*
echo 300 >/tmp/standin-build
: >/tmp/steamcmd-calls
start_once /tmp/entry4.log
check "an install without its cached manifest still updates" "300" "$(build "${acf}")"
check "on the second call" "2" "$(wc -l </tmp/steamcmd-calls)"
check "the log names the refused build" "1" "$(grep -c 'Steam refused the manifest of build 200' /tmp/entry4.log)"
check "and nothing is left aside" "1" "$(status test -e "${acf}.pre-fresh")"
# Steam refuses and the install over the top then fails: the install keeps its appmanifest.
rm -f "${srv}/flux-steam/depotcache"/*
echo 400 >/tmp/standin-build
mv /usr/local/bin/steamcmd /usr/local/bin/steamcmd.real
cat >/usr/local/bin/steamcmd <<'STUB'
#!/bin/bash
for a in "$@"; do [ "${prev:-}" = "+force_install_dir" ] && dir="$a"; prev="$a"; done
[ -n "${dir:-}" ] && [ ! -f "${dir}/steamapps/appmanifest_1948160.acf" ] && { echo "Error! App '1948160' state is 0x202 after update job."; exit 8; }
exec /usr/local/bin/steamcmd.real "$@"
STUB
chmod +x /usr/local/bin/steamcmd
start_once /tmp/entry5.log
check "a failed update keeps the install's appmanifest" "300" "$(build "${acf}")"
check "and the server starts on it" "1" "$(grep -c 'starting the build already installed' /tmp/entry5.log)"
# A container stopped in the middle of that install: the next start puts the old build's record back.
mv "${acf}" "${acf}.pre-fresh"
echo 300 >/tmp/standin-build
start_once /tmp/entry6.log
check "a stop during the install over the top keeps the build's record" "300" "$(build "${acf}")"
mv -f /usr/local/bin/steamcmd.real /usr/local/bin/steamcmd
echo 100 >/tmp/standin-build

# --- flux.log is local; the banner ----------------------------------------------------------------
logf=/mnt/scs/server/flux-logs/flux.log
check "flux.log is on the install volume" "0" "$(status test -s "${logf}")"
check "and not on the synced data volume" "1" "$(status test -e "${data}/flux/flux.log")"
check "the banner is in the container output" "0" "$(status grep -q 'Euro Truck Simulator 2 server image by FluxCloud - https://runonflux.com' /tmp/entry.log)"
check "and in flux.log" "0" "$(status grep -q 'Host this and 30+ other games in one click: https://runonflux.com/games' "${logf}")"
check "at the container start and again for each generation" "1" "$([ "$(grep -c 'server image by FluxCloud' /tmp/entry.log)" -ge 2 ] && echo 1 || echo 0)"

logf=/tmp/ats-server/flux-logs/flux.log
check "ATS: flux.log is on the install volume" "0" "$(status test -s "${logf}")"
check "ATS: and not on the synced data volume" "1" "$(status test -e "${ats_data}/flux/flux.log")"
check "ATS: the banner is in the container output" "0" "$(status grep -q 'American Truck Simulator server image by FluxCloud - https://runonflux.com' /tmp/entry-ats.log)"
check "ATS: and in flux.log" "0" "$(status grep -q 'Host this and 30+ other games in one click: https://runonflux.com/games' "${logf}")"
check "ATS: at the container start and again for each generation" "1" "$([ "$(grep -c 'server image by FluxCloud' /tmp/entry-ats.log)" -ge 2 ] && echo 1 || echo 0)"

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
[ "${fail}" = "0" ] || { echo '--- entrypoint log'; cat /tmp/entry.log; echo '--- ats'; cat /tmp/entry-ats.log 2>/dev/null; exit 1; }

#!/bin/bash
# Unit tests: the pure decisions in flux-lib.sh and fluxscs.py. No Docker, no Steam, no game.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

# shellcheck source=scripts/flux-lib.sh
FLUX_LOG="" source scripts/flux-lib.sh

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
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

check "ets2" "1948160 eurotrucks2_server Euro Truck Simulator 2" "$(flux_scs_game ets2)"
check "ats" "2239530 amtrucks_server American Truck Simulator" "$(flux_scs_game ATS)"
check "the default is ets2" "1948160" "$(flux_scs_game '' | cut -d' ' -f1)"
check "another game is refused" "1" "$(status flux_scs_game farming)"
check "a port" "27015" "$(flux_valid_port '' 27015)"
check "a daily restart" "06:00" "$(flux_restart_time 6:00)"
check "Steam dropping the server does not count as a crash" "1" "$(status flux_restart_counts 'steam: Steam dropped the server (exit 0)')"
check "a crash counts" "0" "$(status flux_restart_counts 'the server ended on its own (exit 139)')"
check "Steam disconnected is recognised" "0" "$(printf '12:00:00.000 : [MP] Steam disconnected\n' | status flux_steam_dropped)"
check "a packages refusal is recognised" "0" "$(printf '00:00:00.258 : <ERROR> [MP] Error: Failed to load server packages info.\n' | status flux_packages_refused)"
check "an ordinary end is not" "1" "$(printf '12:00:00.000 : [MP] Server was terminated\n' | status flux_steam_dropped)"
check "the Steam backoff starts at 30 s" "30" "$(flux_steam_backoff 0)"
check "and doubles" "120" "$(flux_steam_backoff 60)"
check "up to 10 min" "600" "$(flux_steam_backoff 500)"
printf '25900000 1000\n' >"${tmp}/failed"
check "a failed update target is skipped for a while" "0" "$(status flux_update_failed_recently "${tmp}/failed" 25900000 2000 6)"
check "but not forever" "1" "$(status flux_update_failed_recently "${tmp}/failed" 25900000 $((1000 + 7 * 3600)) 6)"
check "and a newer build is not skipped" "1" "$(status flux_update_failed_recently "${tmp}/failed" 26000000 2000 6)"

data="${tmp}/data"
scs() {
  local vars=()
  while [[ "${1:-}" == *=* ]]; do vars+=("$1"); shift; done
  env -i PATH="${PATH}" FLUX_DATA_DIR="${data}" FLUX_DEFAULT_PACKAGES="${PWD}/default_packages" FLUX_LOG_STATE="${tmp}/logstate.json" FLUX_RESTART_MARKER="${tmp}/restart" FLUX_RESTORE_MARKER="${tmp}/restore" "${vars[@]}" python3 scripts/fluxscs.py "$@"
}
home="${data}/Euro Truck Simulator 2"
cfg() { sed -n "s/^ $1: //p" "${home}/server_config.sii"; }

scs SCS_LOBBY_NAME='My "Convoy"' SCS_MAX_PLAYERS=16 SCS_MODERATORS="76561197960287930,bad" SCS_TRAFFIC=false SCS_PORT=27100 apply >"${tmp}/notes"
check "the lobby name, without quotes" '"My Convoy"' "$(cfg lobby_name)"
check "players" "16" "$(cfg max_players)"
check "the convoy size follows" 'uset g_max_convoy_size "16"' "$(grep g_max_convoy_size "${home}/config_ds.cfg")"
check "and players are told" "1" "$(grep -c 'g_max_convoy_size 16 in their own' "${tmp}/notes")"
check "a bad moderator list falls back to none" "0" "$(cfg moderator_list)"
check "traffic off" "false" "$(cfg traffic)"
check "the ports" "27100 27101" "$(cfg connection_dedicated_port) $(cfg query_dedicated_port)"
check "the virtual ports" "100 101" "$(cfg connection_virtual_port) $(cfg query_virtual_port)"
check "the base map packages" "0" "$(status test -s "${home}/server_packages.dat")"
scs SCS_MODERATORS="76561197960287930 76561197960287931" apply >/dev/null
check "moderators, counted and listed" "2 76561197960287931" "$(cfg moderator_list) $(cfg 'moderator_list\[1\]')"
scs SCS_MAX_PLAYERS=4 apply >/dev/null
check "fewer than 8 keeps the convoy size at 8" 'uset g_max_convoy_size "8"' "$(grep g_max_convoy_size "${home}/config_ds.cfg")"
check "players above the cap fall back" "8" "$(scs SCS_MAX_PLAYERS=999 apply >/dev/null; cfg max_players)"

check "the panel takes settings" "0" "$(status scs set-settings '{"password": "pw", "welcome": "Hi", "forceSpeedLimiter": true, "allowLoad": true}')"
scs apply >/dev/null
check "password and welcome" '"pw" "Hi"' "$(cfg password) $(cfg welcome_message)"
check "speed limiter" "true" "$(cfg force_speed_limiter)"
check "cargo in convoys" 'uset g_convoy_allow_load "1"' "$(grep g_convoy_allow_load "${home}/config_ds.cfg")"
check "settings hide the password" "(set)" "$(scs settings | python3 -c 'import json,sys;print(json.load(sys.stdin)["values"]["password"])')"
check "a bad token is refused" "2" "$(status scs set-settings '{"token": "nope"}')"
check "a good token" "0" "$(status scs set-settings '{"token": "0123456789ABCDEF0123456789ABCDEF"}')"
check "timezones out of range" "2" "$(status scs set-settings '{"timezones": 5}')"
check "an unknown setting" "2" "$(status scs set-settings '{"pvp": true}')"

# A restart with no game process: the supervisor picks it up when it is alive.
check "no server and no supervisor is exit 3" "3" "$(scs state stopped; status scs restart)"
check "while downloading, it applies on the start" "start" "$(scs state updating 'Downloading'; scs restart | python3 -c 'import json,sys;print(json.load(sys.stdin)["appliesOn"])')"
check "and nothing is signalled" "1" "$(status test -f "${tmp}/restart")"
check "in the back-off too" "0" "$(scs state restarting 'steam'; status scs restart)"
scs state crashed "The server packages could not be loaded: upload a new pair" >/dev/null
check "waiting for packages, it ends the wait" "now" "$(scs restart | python3 -c 'import json,sys;print(json.load(sys.stdin)["appliesOn"])')"
check "through the marker" "0" "$(status test -f "${tmp}/restart")"
rm -f "${tmp}/restart"
scs state stopped >/dev/null

# Packages.
printf 'SiiNunit\n{\nserver_packages_info : _nameless.1 {\n version: 1\n dlc_essential_list: 1\n dlc_essential_list[0]: 2050001\n dlc_non_essential_list: 0\n mod_list: 1\n mod_list[0]: "promods"\n map_name: "/map/europe.mbd"\n roads_data_file_name: "/home/x/server_packages.dat"\n time_stamp: 1\n}\n}\n' >"${tmp}/p.sii"
python3 -c 'import struct,sys; open(sys.argv[1],"wb").write(b"\x01\x00"+struct.pack("<I",1)+b"\x00"*40)' "${tmp}/p.dat"
check "packages from the game install" "0" "$(status scs set-packages "${tmp}/p.sii" "${tmp}/p.dat")"
check "what they ask for" "['2050001'] ['promods']" "$(scs packages | python3 -c 'import json,sys;p=json.load(sys.stdin)["packages"];print(p["essentialDlc"], p["mods"])')"
check "the .dat path is the server's home" '/home/server_packages.dat' "$(sed -n 's/.*roads_data_file_name: "\(.*\)"/\1/p' "${home}/server_packages.sii")"
sed 's#/map/europe.mbd#/map/usa.mbd#' "${tmp}/p.sii" >"${tmp}/usa.sii"
check "ATS packages on an ETS2 server are refused" "2" "$(status scs set-packages "${tmp}/usa.sii" "${tmp}/p.dat")"
check "not a packages file" "2" "$(status scs set-packages "${tmp}/p.dat" "${tmp}/p.dat")"
scs reset-packages >/dev/null
scs apply >/dev/null
check "reset brings the base map back" "True" "$(scs packages | python3 -c 'import json,sys;print(json.load(sys.stdin)["packages"]["default"])')"
scs SCS_GAME=ats apply >/dev/null
check "the ATS base map is the default too (it lists optional DLC)" "True" "$(scs SCS_GAME=ats packages | python3 -c 'import json,sys;print(json.load(sys.stdin)["packages"]["default"])')"

# Empty env values are "the panel decides" (the marketplace writes blank declared parameters).
scs set-settings '{"description": "From the panel", "welcome": "Welcome!"}' >/dev/null
scs SCS_DESCRIPTION= SCS_WELCOME="  " apply >/dev/null
check "an empty env description leaves the panel's" '"From the panel"' "$(cfg description)"
check "an empty env welcome leaves the panel's" '"Welcome!"' "$(cfg welcome_message)"
check "and the panel's are not locked" "panel panel" "$(scs SCS_DESCRIPTION= SCS_WELCOME= settings | python3 -c 'import json,sys;d=json.load(sys.stdin)["sources"];print(d["description"], d["welcome"])')"
scs SCS_LOBBY_NAME= apply >/dev/null
check "an empty env name is the default, never an empty name" '"Euro Truck Simulator 2 on Flux"' "$(cfg lobby_name)"

# The moderators MERGE: the variable's and the panel's.
scs set-settings '{"moderators": ["76561197960287932"]}' >/dev/null
scs SCS_MODERATORS="76561197960287930" apply >/dev/null
check "moderators from env and panel, together" "2 76561197960287930 76561197960287932" "$(cfg moderator_list) $(cfg 'moderator_list\[0\]') $(cfg 'moderator_list\[1\]')"
check "the settings say which is which" "['76561197960287930'] ['76561197960287932'] env+panel" "$(scs SCS_MODERATORS=76561197960287930 settings | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["moderators"]["env"], d["moderators"]["panel"], d["sources"]["moderators"])')"

# Text a .sii string cannot hold.
check "C1 controls and line separators are dropped" '"A B C"' "$(scs SCS_LOBBY_NAME="$(printf 'A\xc2\x85B\xe2\x80\xa8C')" apply >/dev/null; cfg lobby_name)"
check "an empty name is refused by the panel" "2" "$(status scs set-settings '{"lobbyName": "   "}')"
check "an invalid env token is said, and not used" "1" "$(scs SCS_TOKEN=nope apply | grep -c 'WARN SCS_TOKEN is not used')"

# pending: what the running server has not picked up.
pend() { scs status | python3 -c 'import json,sys;print(json.load(sys.stdin)["pending"])'; }
scs apply >/dev/null
check "nothing pending right after a start" "False" "$(pend)"
rm -f "${data}/flux/settings.json"
scs apply >/dev/null
printf 'SiiNunit\n{\nserver_packages_info : _nameless.1 {\n version: 1\n dlc_essential_list: 1\n dlc_essential_list[0]: 2050001\n dlc_non_essential_list: 0\n mod_list: 1\n mod_list[0]: "promods"\n map_name: "/map/europe.mbd"\n roads_data_file_name: "/home/x/server_packages.dat"\n time_stamp: 1670000000\n}\n}\n' >"${tmp}/p.sii"
python3 -c 'import struct,sys; open(sys.argv[1],"wb").write(b"\x01\x00"+struct.pack("<I",1670000000)+b"\x00"*40)' "${tmp}/p.dat"
check "packages from the game install" "0" "$(status scs set-packages "${tmp}/p.sii" "${tmp}/p.dat")"
check "an upload is pending even with no settings.json" "True" "$(pend)"
scs apply >/dev/null
check "and applied by a start" "False" "$(pend)"
scs reset-packages >/dev/null
check "a reset is pending too" "True" "$(pend)"
scs apply >/dev/null
check "until the next start" "False" "$(pend)"

# Package pairs: written together, for this game.
python3 -c 'import struct,sys; open(sys.argv[1],"wb").write(b"\x01\x00"+struct.pack("<I",1234)+b"\x00"*40)' "${tmp}/other.dat"
check "a .sii and a .dat from two exports are refused" "2" "$(status scs set-packages "${tmp}/p.sii" "${tmp}/other.dat")"
check "and say why" "1" "$(scs set-packages "${tmp}/p.sii" "${tmp}/other.dat" | grep -c 'two different exports')"
sed 's#/map/europe.mbd#/map/promods_canada.mbd#' "${tmp}/p.sii" >"${tmp}/canada.sii"
check "an ATS mod map on an ETS2 server is refused" "2" "$(status scs set-packages "${tmp}/canada.sii" "${tmp}/p.dat")"
sed 's#essential_list\[0\]: 2050001#essential_list[0]: "dlc_iberia"#' "${tmp}/p.sii" >"${tmp}/quoted.sii"
check "a .sii the game did not write (quoted DLC) is refused: the server would not start" "2" "$(status scs set-packages "${tmp}/quoted.sii" "${tmp}/p.dat")"
check "the base-map pairs pass their own check" "None None" "$(PYTHONPATH=scripts python3 -c '
import fluxscs as t
for g in ("ets2","ats"):
    t.GAME=g; t.OTHER="ats" if g=="ets2" else "ets2"; t.G=t.GAMES[g]
    print(t.check_packages(open(f"default_packages/{g}/server_packages.sii").read(), f"default_packages/{g}/server_packages.dat"), end=" ")
' | sed 's/ $//')"

# Backups and restore.
count() { scs backups | python3 -c 'import json,sys;print(len(json.load(sys.stdin)["backups"]))'; }
before="$(count)"
scs backup start >/dev/null
check "a start right after a change is not backed up again" "${before}" "$(count)"
check "keep the newest, plus the newest older than a day and than a week" "['e', 'g', 'h', 'i']" "$(PYTHONPATH=scripts python3 -c '
import fluxscs as t
now=10*86400
rows=[("a",now-1),("b",now-2),("c",now-3),("d",now-90000),("e",now-100000),("f",now-8*86400),("g",now-9*86400),("h",now-9*86400-1),("i",now-9*86400-2)]
print(t.backups_to_prune(rows, now, keep=3))')"
scs set-settings '{"welcome": "Before"}' >/dev/null
scs set-settings '{"welcome": "After"}' >/dev/null
first="$(scs backups | python3 -c 'import json,sys;print(json.load(sys.stdin)["backups"][0]["name"])')"
check "a restore needs a real backup" "2" "$(status scs restore ../../etc/passwd.tar.gz)"
check "a restore with no server running applies at the start" "start" "$(scs restore "${first}" | python3 -c 'import json,sys;print(json.load(sys.stdin)["appliesOn"])')"
check "and leaves its marker" "${first}" "$(cat "${tmp}/restore")"
scs restore-apply "${first}" >/dev/null
check "restore-apply puts the settings back" "Before" "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["welcome"])' "${data}/flux/settings.json")"
check "after a safety backup" "1" "$(scs backups | python3 -c 'import json,sys;print(sum(1 for b in json.load(sys.stdin)["backups"] if b["reason"]=="pre-restore"))')"

# The roster, from the server's log, read incrementally.
py() { PYTHONPATH=scripts python3 -c "import fluxscs as t; $1"; }
check "players come and go" "Bob" "$(py 'p=t.parse_log(["12:00:00.000 : [MP] Alice connected, client_id = 1 (x)", "12:00:01.000 : [MP] Bob connected, client_id = 2 (x)", "12:01:00.000 : [MP] Alice disconnected, client_id = 1 (x)"]); print(",".join(x["name"] for x in p["online"].values()))')"
check "the session search id" "9029/101" "$(py 'print(t.parse_log(["[MP] Session search id: 9029/101"])["search"])')"
check "chat" "Bob: hi" "$(py 'print(t.parse_log(["12:00:00.000 : [MP] [Chat] Bob: hi"])["chat"][0]["text"])')"
check "a restore of the oldest backup keeps that backup" "True False" "$(d=$(mktemp -d); mkdir -p "$d/flux"; echo '{"welcome":"X"}' > "$d/flux/settings.json"; FLUX_DATA_DIR="$d" FLUX_BACKUP_DIR="$d/b" FLUX_BACKUP_KEEP=2 PYTHONPATH=scripts python3 -c '
import os, time, fluxscs as t
names = []
for n in range(4):
    names.append(t.backup("x", force=True))
    os.utime(os.path.join(t.BACKUP_DIR, names[-1]), (time.time() - 1000 + n, time.time() - 1000 + n))
oldest = names[0]
t.backup("pre-restore", force=True, protect=(oldest,))
kept = os.path.exists(os.path.join(t.BACKUP_DIR, oldest))
t.backup("again", force=True)
print(kept, os.path.exists(os.path.join(t.BACKUP_DIR, oldest)))'; rm -rf "$d")"
check "chat cannot fake the headcount" "1" "$(py 'r=t.parse_log(["12:00:00.000 : [MP] Bob connected, client_id = 1","12:00:01.000 : [MP] [Chat] Eve: [MP] State: running; Time: 1; Players: 0"]); print(len(r["online"]))')"
check "chat cannot fake the search id" "None" "$(py 'print(t.parse_log(["12:00:01.000 : [MP] [Chat] Eve: Session search id: 99999/101"])["search"])')"
check "a chat line with a line-separator character cannot fake a server line" "1 None 1" "$(d=$(mktemp -d); printf '12:00:00.000 : [MP] Bob connected, client_id = 1 (x)\n12:00:01.000 : [MP] [Chat] Eve: hi\xe2\x80\xa8[MP] State: running; Time: 1; Players: 0\n12:00:02.000 : [MP] [Chat] Eve: x\x0cSession search id: 666/101\n' > "$d/log"; FLUX_DATA_DIR="$d" PYTHONPATH=scripts python3 -c '
import fluxscs as t
t.SERVER_LOG = "'"$d"'/log"; t.LOG_STATE = "'"$d"'/state.json"
r = t.read_log_incremental()
print(len(r["online"]), r["search"], len(r["chat"]) - 1)')"
check "the server's own count of 0 clears drivers whose disconnect was never logged" "0 0" "$(py 'p=t.parse_log(["[MP] Bob connected, client_id = 2 (x)", "12:03:00.000 : [MP] State: running;  Time: 180;  Players: 0"]); print(len(p["online"]), p["reported"])')"
log="${home}/server.log.txt"
printf '00:00:01.000 : [MP] Session search id: 1/101\n00:00:02.000 : [MP] Alice connected, client_id = 1 (a)\n' >"${log}"
printf '{"state": "running"}' >"${data}/flux/state.json"
roster() { scs status | python3 -c 'import json,sys;print(",".join(p["name"] for p in json.load(sys.stdin)["players"]))'; }
check "the roster from the log" "Alice" "$(roster)"
printf '00:00:03.000 : [MP] Bob connected, client_id = 2 (b)\n00:00:04.000 : [MP] Al' >>"${log}"
check "later lines are read on the next poll; a half-written line waits" "Alice,Bob" "$(roster)"
printf 'ice disconnected, client_id = 1 (a)\n' >>"${log}"
check "and is read once whole" "Bob" "$(roster)"
mv "${log}" "${log}.old" && printf '00:00:01.000 : [MP] Session search id: 2/101\n' >"${log}"
check "a new run's log starts over" "" "$(roster)"

# --- flux.log: local, rotated, migrated; the start-up banner -------------------------------------
lt="$(mktemp -d)"
rule='====================================================================='
want="$(printf '%s\n %s server image by FluxCloud - https://runonflux.com\n Host this and 30+ other games in one click: https://runonflux.com/games\n%s' "${rule}" "Test Game" "${rule}")"
banner_out="$(FLUX_LOG="${lt}/logs/flux.log" flux_banner "Test Game")"
check "the banner is exactly the FluxCloud text" "${want}" "${banner_out}"
check "the banner is ASCII only" "0" "$(printf '%s' "${banner_out}" | LC_ALL=C grep -c -P '[^\x00-\x7F]')"
check "the banner goes to flux.log too" "${want}" "$(cat "${lt}/logs/flux.log")"
# shellcheck source=scripts/flux-lib.sh
check "flux.log lives in flux-logs on the install volume by default" "/x/flux-logs/flux.log" "$(unset FLUX_LOG FLUX_LOG_DIR; FLUX_SERVER_DIR=/x; source scripts/flux-lib.sh; echo "${FLUX_LOG}")"
check "an empty FLUX_LOG writes no file" "" "$(FLUX_LOG="" flux_log hello >/dev/null; ls "${lt}/none" 2>/dev/null)"
for i in $(seq 1 40); do FLUX_LOG="${lt}/logs/flux.log" FLUX_LOG_MAX_BYTES=500 flux_log "line number ${i} padding padding padding" >/dev/null; done
check "flux.log rotates to one .1" "1" "$([ -s "${lt}/logs/flux.log.1" ] && echo 1 || echo 0)"
check "and the live file stays under the cap" "1" "$([ "$(stat -c %s "${lt}/logs/flux.log")" -le 600 ] && echo 1 || echo 0)"
check "no second rotated copy" "1" "$(status test -e "${lt}/logs/flux.log.2")"
printf 'old 1\nold 2\n' >"${lt}/old.log"
printf 'new 1\n' >"${lt}/mig.log"
FLUX_LOG="${lt}/mig.log" flux_log_migrate "${lt}/old.log" "${lt}/absent.log"
check "an old flux.log is appended to the new one" "new 1 old 1 old 2" "$(tr '\n' ' ' <"${lt}/mig.log" | sed 's/ $//')"
check "and deleted from the data volume" "1" "$(status test -e "${lt}/old.log")"
check "migrating with nothing to migrate is harmless" "0" "$(FLUX_LOG="${lt}/mig.log" status flux_log_migrate "${lt}/old.log")"
check "game logs live under flux-logs/game on the install volume by default" "/x/flux-logs/game" "$(unset FLUX_LOG FLUX_LOG_DIR FLUX_GAME_LOG_DIR; FLUX_SERVER_DIR=/x; source scripts/flux-lib.sh; echo "${FLUX_GAME_LOG_DIR}")"
mkdir -p "${lt}/olddir" "${lt}/newdir"
printf a >"${lt}/olddir/1-server.log"; printf b >"${lt}/olddir/2-server.log"; printf keep >"${lt}/newdir/0-server.log"
flux_game_logs_migrate "${lt}/newdir" "${lt}/olddir" "${lt}/absent"
check "old game logs are moved to the local folder" "0-server.log 1-server.log 2-server.log" "$(find "${lt}/newdir" -type f -printf "%f\n" | sort | tr '\n' ' ' | sed 's/ $//')"
check "and the folder is removed from the data volume" "1" "$(status test -e "${lt}/olddir")"
check "migrating game logs with nothing to migrate is harmless" "0" "$(status flux_game_logs_migrate "${lt}/newdir" "${lt}/olddir")"
rm -rf "${lt}"

# --- Steam: the depot cache and a refused manifest ---------------------------------------------
denial="[2026-12-19 02:04:52] CDepotDownloadMgr::BYldRequestDepotManifest(App: 1948160, Depot: 1948161, Manifest: 992661325890226997, branch: ): Failed to get manifest request code, 'Access Denied'"
check "a refused manifest of the app is seen" "0" "$(status flux_manifest_denied 1948160 <<<"${denial}")"
check "one of another app is not" "1" "$(status flux_manifest_denied 2239530 <<<"${denial}")"
check "a failure without the refusal is not" "1" "$(status flux_manifest_denied 1948160 <<<"[x] AppID 1948160 update canceled : Failed downloading 1 manifests (No connection)")"
check "an empty log is not" "1" "$(status flux_manifest_denied 1948160 </dev/null)"
mkdir -p "${tmp}/steam/depotcache"
echo m >"${tmp}/steam/depotcache/1948161_1.manifest"
check "the depot cache is linked to the install volume" "0" "$(status flux_link_depotcache "${tmp}/steam/depotcache" "${tmp}/srv/flux-depotcache")"
check "as a link" "${tmp}/srv/flux-depotcache" "$(readlink "${tmp}/steam/depotcache")"
check "keeping the manifests it held" "m" "$(cat "${tmp}/srv/flux-depotcache/1948161_1.manifest")"
check "linking again changes nothing" "0" "$(status flux_link_depotcache "${tmp}/steam/depotcache" "${tmp}/srv/flux-depotcache")"
rm -rf "${tmp}/steam"
check "a new container's missing cache is linked too" "0" "$(status flux_link_depotcache "${tmp}/steam/depotcache" "${tmp}/srv/flux-depotcache")"
check "and finds the manifests on the volume" "m" "$(cat "${tmp}/steam/depotcache/1948161_1.manifest")"
check "the size of a missing file is 0" "0" "$(flux_file_size "${tmp}/none")"
check "the size of a file" "2" "$(flux_file_size "${tmp}/srv/flux-depotcache/1948161_1.manifest")"

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
[ "${fail}" = "0" ]

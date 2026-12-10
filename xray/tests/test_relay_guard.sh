#!/usr/bin/env bash
#
# Exit-IP guard: a guarded SOCKS5/HTTP/HTTPS upstream is routed to a
# blackhole when its exit IP changes or it stops answering, released when the
# IP is back, and its cron job disappears with the last guarded profile.

# Globals are shared with the sourced modules, which ShellCheck cannot see.
# shellcheck disable=SC2034,SC2154

set -euo pipefail

testDirectory=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "${testDirectory}/load_modules.sh"

temporaryDirectory=$(mktemp -d /tmp/xray-relay-guard-test.XXXXXX)
trap 'rm -rf "${temporaryDirectory}"' EXIT

configPath="${temporaryDirectory}/conf/"
relayStateFile="${temporaryDirectory}/relay_config.json"
relayLockFile="${temporaryDirectory}/relay.lock"
mkdir -p "${configPath}"

xrayBinary="${temporaryDirectory}/xray"
printf '#!/usr/bin/env bash\nexit 0\n' >"${xrayBinary}"
chmod +x "${xrayBinary}"

restartCount=0
cronEntry=none
echoContent() { :; }
restartXray() { restartCount=$((restartCount + 1)); }
installCronRelaySubscription() { :; }
removeCronRelaySubscription() { :; }
installCronRelayGuard() { cronEntry=$1; }
removeCronRelayGuard() { cronEntry=none; }
relayGuardRetryDelay=0

# The exit IP the fake proxy currently has; empty means unreachable.
exitIp=203.0.113.5
# Probes run in a command substitution, so they are counted in a file.
probeLog="${temporaryDirectory}/probes"
probeRelayExitIp() {
    echo probe >>"${probeLog}"
    [[ -n "${exitIp}" ]] && echo "${exitIp}"
}
probeCount() {
    wc -l <"${probeLog}" | tr -d ' '
}

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

routeTag() {
    jq -r 'first(.routing.rules[] | select(.inboundTag == ["VLESSTCP"])).outboundTag' "${configPath}09_routing.json"
}
guardField() {
    jq -r --arg field "$1" '.profiles[0].guard[$field]' "${relayStateFile}"
}

jq -n '{version:2,profiles:[
    {id:"px",name:"px",source:"manual",outboundTag:"relay_profile_px",outboundFile:"relay_px_tail_outbound.json",
     selectors:[{inboundTags:["VLESSTCP"],users:[]}],
     tcp:{mode:"relay",protocol:"socks5",label:"SOCKS5",address:"198.51.100.7",port:"1080"},
     udp:{mode:"shared",protocol:"socks5",label:"SOCKS5",address:"198.51.100.7",port:"1080"}},
    {id:"ss",name:"ss",source:"manual",outboundTag:"relay_profile_ss",outboundFile:"relay_ss_tail_outbound.json",
     selectors:[{inboundTags:["VLESSWS"],users:[]}],
     tcp:{mode:"relay",protocol:"shadowsocks",label:"ss"},udp:{mode:"direct"}}
]}' >"${relayStateFile}"
jq -n '{outbounds:[{tag:"relay_profile_px",protocol:"socks",settings:{servers:[
    {address:"198.51.100.7",port:1080,users:[{user:"alice",pass:"p\"w\\d"}]}]}}]}' >"${configPath}relay_px_tail_outbound.json"
echo '{"outbounds":[{"tag":"relay_profile_ss"}]}' >"${configPath}relay_ss_tail_outbound.json"
echo '{"routing":{"rules":[]}}' >"${configPath}09_routing.json"
rebuildRelayRouting

# --- curl config ----------------------------------------------------------------
config=$(buildRelayProbeCurlConfig "${configPath}relay_px_tail_outbound.json")
[[ "${config}" == *'socks5-hostname = "198.51.100.7:1080"'* ]] || fail "socks probe should use socks5-hostname"
[[ "${config}" == *'proxy-user = "alice:p\"w\\d"'* ]] || fail "credentials should be quoted for a curl config"

jq -n '{outbounds:[{protocol:"http",settings:{servers:[{address:"198.51.100.8",port:443}]},
    streamSettings:{security:"tls",tlsSettings:{serverName:"proxy.example"}}}]}' >"${temporaryDirectory}/https.json"
config=$(buildRelayProbeCurlConfig "${temporaryDirectory}/https.json")
[[ "${config}" == *'proxy = "https://proxy.example:443"'* && "${config}" == *'resolve = "proxy.example:443:198.51.100.8"'* ]] \
    || fail "https probe should verify the SNI name and connect to the address"
[[ "${config}" != *proxy-user* ]] || fail "no credentials, no proxy-user"

jq -n '{outbounds:[{protocol:"http",settings:{servers:[{address:"proxy.example",port:8080}]}}]}' >"${temporaryDirectory}/http.json"
[[ "$(buildRelayProbeCurlConfig "${temporaryDirectory}/http.json")" == 'proxy = "http://proxy.example:8080"' ]] \
    || fail "http probe config"

isIPv4Address 1.1.1.1 || fail "1.1.1.1 is an IPv4 address"
isIPv4Address 1.1.1.256 && fail "octets above 255 are invalid"
isIPv4Address 1.1.1 && fail "three octets are invalid"

# --- enabling ---------------------------------------------------------------------
# Only plain proxy upstreams can be guarded.
configureRelayGuard ss </dev/null && fail "a Shadowsocks upstream cannot be guarded"

# Enter = detected IP, then the 12 hour interval.
configureRelayGuard px <<<$'\n2' || fail "enabling the guard should succeed"
[[ "$(guardField expectedIp)" == 203.0.113.5 && "$(guardField intervalHours)" == 12 && "$(guardField blocked)" == false ]] \
    || fail "guard should record the detected IP and interval"
[[ "${cronEntry}" == 12 ]] || fail "cron should run at the guard interval, got ${cronEntry}"
[[ "$(routeTag)" == relay_profile_px ]] || fail "a healthy upstream keeps its route"
[[ ! -f "${configPath}${relayBlockedOutboundFile}" ]] || fail "no blackhole outbound while nothing is blocked"

# --- scheduled checks -------------------------------------------------------------
# Not due yet: nothing is probed.
: >"${probeLog}"
checkRelayExitIps || fail "check should succeed"
(($(probeCount) == 0)) || fail "a profile checked moments ago must not be probed again"

# Same IP: no restart, no block.
restartCount=0
checkRelayExitIps force
[[ "$(guardField blocked)" == false && ${restartCount} -eq 0 ]] || fail "unchanged IP must not block or restart"

# IP changed: TCP and UDP go to the blackhole.
exitIp=203.0.113.99
checkRelayExitIps force
[[ "$(guardField blocked)" == true && "$(guardField lastIp)" == 203.0.113.99 ]] || fail "changed IP must block"
[[ "$(routeTag)" == relay_blocked ]] || fail "blocked upstream must route to the blackhole"
jq -e '[.routing.rules[] | select(.inboundTag == ["VLESSTCP"]) | .outboundTag] == ["relay_blocked","relay_blocked"]' \
    "${configPath}09_routing.json" >/dev/null || fail "tcp and udp must both be blocked"
jq -e '.outbounds[0] | .tag == "relay_blocked" and .protocol == "blackhole"' "${configPath}${relayBlockedOutboundFile}" >/dev/null \
    || fail "blackhole outbound should exist"
jq -e 'first(.routing.rules[] | select(.inboundTag == ["VLESSWS"])).outboundTag == "relay_profile_ss"' \
    "${configPath}09_routing.json" >/dev/null || fail "other upstreams are not affected"
((restartCount == 1)) || fail "blocking restarts Xray once"

# Still wrong: stays blocked without another restart.
checkRelayExitIps force
[[ "$(guardField blocked)" == true && ${restartCount} -eq 1 ]] || fail "still-blocked upstream must not restart Xray again"

# IP back: released.
exitIp=203.0.113.5
checkRelayExitIps force
[[ "$(guardField blocked)" == false && "$(routeTag)" == relay_profile_px ]] || fail "restored IP must release the block"
[[ ! -f "${configPath}${relayBlockedOutboundFile}" ]] || fail "blackhole outbound should be removed again"
jq -e '[.routing.rules[] | select(.outboundTag == "relay_blocked")] | length == 0' "${configPath}09_routing.json" >/dev/null \
    || fail "no stale blackhole rules"

# Unreachable: blocked after the retry.
exitIp=
: >"${probeLog}"
checkRelayExitIps force
[[ "$(guardField blocked)" == true && "$(guardField reason)" == "上游无法连接" ]] || fail "unreachable upstream must block"
(($(probeCount) == 2)) || fail "an unreachable upstream is retried once"

# --- several guarded upstreams ------------------------------------------------------
# Each upstream has its own guard; removing one leaves the others alone.
stateBefore=$(cat "${relayStateFile}")
exitIp=203.0.113.5
checkRelayExitIps force
jq '.profiles += [.profiles[0] | .id = "p2" | .name = "p2" | .outboundTag = "relay_profile_p2" |
    .outboundFile = "relay_p2_tail_outbound.json" | .selectors = [{inboundTags:["Hysteria2"],users:[]}] | del(.guard)]' \
    "${relayStateFile}" >"${relayStateFile}.new"
mv "${relayStateFile}.new" "${relayStateFile}"
echo '{"outbounds":[{"tag":"relay_profile_p2"}]}' >"${configPath}relay_p2_tail_outbound.json"
configureRelayGuard p2 <<<$'\n1' || fail "second guard should enable"
[[ "${cronEntry}" == 6 ]] || fail "the shared job runs at the shortest interval (6), got ${cronEntry}"
# Profile 3 in the list is p2.
removeRelayProfile <<<"3" || fail "removing the second guarded upstream should succeed"
[[ "${cronEntry}" == 12 ]] || fail "the job must stay for the remaining guard at its own interval, got ${cronEntry}"
[[ "$(guardField enabled)" == true && "$(guardField expectedIp)" == 203.0.113.5 ]] || fail "the other guard must be untouched"
[[ "$(routeTag)" == relay_profile_px ]] || fail "the other upstream keeps its route"
echo "${stateBefore}" >"${relayStateFile}"
rebuildRelayRouting

# --- blocked UDP ----------------------------------------------------------------------
# A TCP-only upstream can drop UDP instead of letting it leave directly; that
# needs the blackhole outbound even while the guard is happy.
udpBefore=$(cat "${relayStateFile}")
jq '.profiles[0].guard.blocked = false | .profiles[0].udp = {mode:"block"}' "${relayStateFile}" >"${relayStateFile}.new"
mv "${relayStateFile}.new" "${relayStateFile}"
rebuildRelayRouting
jq -e '[.routing.rules[] | select(.inboundTag == ["VLESSTCP"]) | [.network, .outboundTag]] ==
    [["tcp","relay_profile_px"],["udp","relay_blocked"]]' "${configPath}09_routing.json" >/dev/null \
    || fail "udp.mode block must send only UDP to the blackhole"
[[ -f "${configPath}${relayBlockedOutboundFile}" ]] || fail "blocked UDP needs the blackhole outbound"
jq '.profiles[0].udp = {mode:"direct"}' "${relayStateFile}" >"${relayStateFile}.new"
mv "${relayStateFile}.new" "${relayStateFile}"
rebuildRelayRouting
jq -e '[.routing.rules[] | select(.inboundTag == ["VLESSTCP"]) | .network] == ["tcp"]' "${configPath}09_routing.json" >/dev/null \
    || fail "direct UDP has no relay rule"
[[ ! -f "${configPath}${relayBlockedOutboundFile}" ]] || fail "blackhole outbound removed when unused"
echo "${udpBefore}" >"${relayStateFile}"
rebuildRelayRouting

# --- cleanup ----------------------------------------------------------------------
# Deleting the upstream (menu choice 1 of the profile list) drops the cron job
# and the blackhole.
removeRelayProfile <<<"1" || fail "removing the profile should succeed"
[[ "${cronEntry}" == none ]] || fail "cron must be removed with the last guarded profile"
[[ ! -f "${configPath}${relayBlockedOutboundFile}" ]] || fail "blackhole outbound must go with the blocked profile"
jq -e '[.routing.rules[] | select(.outboundTag == "relay_blocked")] | length == 0' "${configPath}09_routing.json" >/dev/null \
    || fail "no blackhole rules after removal"

# Disabling keeps the upstream and removes the cron job.
exitIp=203.0.113.5
jq '.profiles[0] += {tcp:{protocol:"http",label:"HTTP"},outboundFile:"relay_ss_tail_outbound.json"}' "${relayStateFile}" >"${relayStateFile}.new"
mv "${relayStateFile}.new" "${relayStateFile}"
configureRelayGuard ss <<<$'198.51.100.200\n1' || fail "enabling with a manual IP should succeed"
[[ "$(guardField blocked)" == true && "${cronEntry}" == 6 ]] || fail "a manual IP that differs from the live one blocks at once"
disableRelayGuard ss || fail "disabling should succeed"
[[ "$(jq -r '.profiles[0] | has("guard")' "${relayStateFile}")" == false && "${cronEntry}" == none ]] \
    || fail "disabling removes the guard and its cron job"
jq -e '.routing.rules[0].outboundTag == "relay_profile_ss"' "${configPath}09_routing.json" >/dev/null \
    || fail "disabling releases the block"

# Removing every relay clears the job too.
configureRelayGuard ss <<<$'\n1' || fail "re-enable"
[[ "${cronEntry}" == 6 ]] || fail "cron back"
removeRelay || fail "removeRelay should succeed"
[[ "${cronEntry}" == none ]] || fail "removing all relays must clear the guard cron job"

echo "relay guard tests passed"

# ==================== Relay exit-IP guard ====================
#
# A SOCKS5/HTTP/HTTPS upstream may sit on a dynamic address: the proxy keeps
# answering, but traffic leaves from another IP. A guarded profile records the
# exit IP it is expected to have. A scheduled job asks an IP echo service
# through the proxy and, when the answer differs or the proxy is unreachable,
# marks the profile blocked: rebuildRelayRouting then points its rules at a
# blackhole outbound, so clients get a connection error instead of leaving
# from the wrong address (or directly). The block is lifted by the first
# check that sees the expected IP again.
#
# Profile state: guard = {enabled, expectedIp, intervalHours, blocked, reason,
# lastIp, lastChecked}.

relayBlockedOutboundTag=relay_blocked
relayBlockedOutboundFile=relay_blocked_tail_outbound.json
# IPv4-only echo services, tried in order until one answers.
relayGuardServices=(https://api.ipify.org https://ipv4.icanhazip.com https://v4.ident.me)
relayGuardRetryDelay=15

isIPv4Address() {
    local IFS=. octet
    [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    for octet in $1; do
        ((10#${octet} <= 255)) || return 1
    done
}

relayProfileSupportsGuard() {
    jq -e '.tcp.protocol == "socks5" or .tcp.protocol == "http" or .tcp.protocol == "https"' <<<"$1" >/dev/null 2>&1
}

# Print the curl config that sends a request through the proxy described by
# a relay outbound file. Credentials stay out of the process list this way.
buildRelayProbeCurlConfig() {
    local outboundFile=$1
    jq -r '
        def quoted: "\"" + (gsub("\\\\"; "\\\\") | gsub("\""; "\\\"")) + "\"";
        def hostPort($host; $port): (if ($host | contains(":")) then "[" + $host + "]" else $host end) + ":" + ($port | tostring);
        .outbounds[0] as $outbound |
        $outbound.settings.servers[0] as $server |
        ($outbound.streamSettings.tlsSettings.serverName // "") as $sni |
        ($server.address | test("^[0-9.]+$|:")) as $addressIsIp |
        (if $outbound.protocol == "socks" then
            ["socks5-hostname = " + (hostPort($server.address; $server.port) | quoted)]
         elif $sni == "" then
            ["proxy = " + ("http://" + hostPort($server.address; $server.port) | quoted)]
         elif $sni != $server.address and $addressIsIp then
            # The certificate is issued for the SNI, the proxy lives at the IP.
            ["proxy = " + ("https://" + hostPort($sni; $server.port) | quoted),
             "resolve = " + ($sni + ":" + ($server.port | tostring) + ":" + $server.address | quoted)]
         else
            ["proxy = " + ("https://" + hostPort($server.address; $server.port) | quoted)]
         end) +
        (if (($server.users // []) | length) > 0 then
            ["proxy-user = " + ($server.users[0].user + ":" + $server.users[0].pass | quoted)]
         else [] end) | .[]
    ' "${outboundFile}"
}

# Print the IPv4 address traffic leaves from when it goes through the given
# relay outbound file. Fails when no echo service could be reached.
probeRelayExitIp() {
    local outboundFile=$1 curlConfig service answer
    command -v curl >/dev/null 2>&1 || return 1
    curlConfig=$(buildRelayProbeCurlConfig "${outboundFile}") || return 1
    [[ -n "${curlConfig}" ]] || return 1
    for service in "${relayGuardServices[@]}"; do
        answer=$(curl --config - --silent --fail --connect-timeout 10 --max-time 20 "${service}" <<<"${curlConfig}" 2>/dev/null) || continue
        answer=${answer//[[:space:]]/}
        if isIPv4Address "${answer}"; then
            echo "${answer}"
            return 0
        fi
    done
    return 1
}

# Same, with one retry so a short network hiccup does not block an upstream
# until the next scheduled check.
probeRelayExitIpWithRetry() {
    probeRelayExitIp "$1" && return 0
    sleep "${relayGuardRetryDelay}"
    probeRelayExitIp "$1"
}

setRelayGuardCronEntry() {
    local entry=${1:-} backupFile=/opt/xray-agent/backup_crontab.cron
    crontab -l >"${backupFile}" 2>/dev/null || true
    {
        sed '/xray-agent-check-relay/d' "${backupFile}"
        [[ -n "${entry}" ]] && echo "${entry}"
    } >"${backupFile}.new"
    mv "${backupFile}.new" "${backupFile}"
    crontab "${backupFile}"
}

installCronRelayGuard() {
    local hours=$1
    touch /opt/xray-agent/crontab_relay.log
    chmod 600 /opt/xray-agent/crontab_relay.log
    setRelayGuardCronEntry "41 */${hours} * * * /bin/bash /opt/xray-agent/install.sh CheckRelay >> /opt/xray-agent/crontab_relay.log 2>&1 # xray-agent-check-relay"
}

removeCronRelayGuard() {
    setRelayGuardCronEntry
}

# One job serves every guarded profile: it runs at the shortest interval in
# use and each profile is only probed when its own interval has passed.
refreshRelayGuardCron() {
    ensureRelayStateV2 || return 1
    local hours
    hours=$(jq -r '[.profiles[]? | select(.guard.enabled == true) | .guard.intervalHours] | min // empty' "${relayStateFile}")
    if [[ -n "${hours}" ]]; then
        installCronRelayGuard "${hours}"
    else
        removeCronRelayGuard
    fi
}

# Create or remove the blackhole outbound used by profiles the guard blocked
# and by TCP-only upstreams whose UDP is dropped (udp.mode "block").
syncRelayBlockedOutbound() {
    if jq -e 'any(.profiles[]?; .guard.blocked == true or .udp.mode == "block")' "${relayStateFile}" >/dev/null 2>&1; then
        jq -n --arg tag "${relayBlockedOutboundTag}" '{outbounds:[{tag:$tag,protocol:"blackhole"}]}' \
            >"${configPath}${relayBlockedOutboundFile}" || return 1
        chmod 600 "${configPath}${relayBlockedOutboundFile}"
    else
        rm -f "${configPath}${relayBlockedOutboundFile}"
    fi
}

# Probe every guarded profile that is due and block or release it. With
# "force" every guarded profile is probed regardless of its interval.
# Call through checkRelayExitIps, which takes the relay lock.
evaluateRelayGuards() {
    local force=${1:-} state profileId profile name expectedIp interval lastChecked wasBlocked
    local now currentIp blocked reason routingChanged=false checked=0
    ensureRelayStateV2 || return 1
    state=$(jq -c . "${relayStateFile}") || return 1
    now=$(date +%s)
    while read -r profileId; do
        profile=$(jq -c --arg id "${profileId}" 'first(.profiles[] | select(.id == $id))' <<<"${state}")
        name=$(jq -r '.name' <<<"${profile}")
        expectedIp=$(jq -r '.guard.expectedIp' <<<"${profile}")
        interval=$(jq -r '.guard.intervalHours // 6' <<<"${profile}")
        lastChecked=$(jq -r '.guard.lastChecked // 0' <<<"${profile}")
        wasBlocked=$(jq -r '.guard.blocked // false' <<<"${profile}")
        # Ten minutes of slack: cron never fires at exactly the same second.
        if [[ "${force}" != "force" ]] && ((now - lastChecked < interval * 3600 - 600)); then
            continue
        fi
        checked=$((checked + 1))
        if currentIp=$(probeRelayExitIpWithRetry "${configPath}$(jq -r '.outboundFile' <<<"${profile}")"); then
            if [[ "${currentIp}" == "${expectedIp}" ]]; then
                blocked=false
                reason=
                echoContent green " ---> [${name}] 出口IP正常: ${currentIp}"
            else
                blocked=true
                reason="出口IP已变为 ${currentIp}"
                echoContent red " ---> [${name}] 出口IP已从 ${expectedIp} 变为 ${currentIp}，阻断该上游"
            fi
        else
            currentIp=
            blocked=true
            reason="上游无法连接"
            echoContent red " ---> [${name}] 无法通过上游探测出口IP，阻断该上游"
        fi
        if [[ "${wasBlocked}" == "true" && "${blocked}" == "false" ]]; then
            echoContent green " ---> [${name}] 出口IP已恢复，解除阻断"
        fi
        [[ "${wasBlocked}" != "${blocked}" ]] && routingChanged=true
        state=$(jq -c --arg id "${profileId}" --argjson blocked "${blocked}" --arg reason "${reason}" \
            --arg lastIp "${currentIp}" --argjson now "${now}" '
            .profiles |= map(if .id == $id then
                .guard += {blocked:$blocked,reason:$reason,lastIp:$lastIp,lastChecked:$now}
            else . end)' <<<"${state}") || return 1
    done < <(jq -r '.profiles[]? | select(.guard.enabled == true) | .id' <<<"${state}")

    ((checked > 0)) || return 0
    if [[ "${routingChanged}" == "true" ]]; then
        commitRelayChange "更新出口IP守护" writeRelayState "${state}" || return 1
        restartXray
    else
        writeRelayState "${state}"
    fi
}

checkRelayExitIps() {
    withRelayLock evaluateRelayGuards "$@"
}

# List the profiles a guard can be set on and let the user pick one; the id
# is returned in relayGuardSelectedId.
selectRelayGuardProfile() {
    local candidates count selection
    relayGuardSelectedId=
    candidates=$(jq -c '[.profiles[]? | select(.tcp.protocol == "socks5" or .tcp.protocol == "http" or .tcp.protocol == "https")]' "${relayStateFile}") || return 1
    count=$(jq 'length' <<<"${candidates}")
    if ((count == 0)); then
        echoContent yellow " ---> 没有 SOCKS5 / HTTP / HTTPS 上游，出口IP守护仅支持这三种"
        return 1
    fi
    jq -r 'to_entries[] | "\(.key + 1).\(.value.name) [\(.value.tcp."label") \(.value.tcp.address):\(.value.tcp.port)] " +
        (if .value.guard.enabled == true then
            "守护: 预期 \(.value.guard.expectedIp) / 每 \(.value.guard.intervalHours) 小时 / " +
            (if .value.guard.blocked == true then "已阻断（\(.value.guard.reason)）" else "正常" end)
         else "守护: 未启用" end)' <<<"${candidates}"
    echoContent yellow "0.返回上一级"
    echoContent yellow "00.返回主菜单"
    read -r -p "请选择上游:" selection
    menuNavigate "${selection}" && return 1
    if [[ ! "${selection}" =~ ^[0-9]+$ ]] || ((selection < 1 || selection > count)); then
        echoContent red " ---> 上游选项无效"
        return 1
    fi
    relayGuardSelectedId=$(jq -r --argjson index "$((selection - 1))" '.[$index].id' <<<"${candidates}")
}

# Enable the guard on a profile, or change its expected IP and interval.
configureRelayGuard() {
    local profileId=$1 profile detectedIp expectedIp intervalChoice interval wasBlocked blocked=false reason="" newState
    ensureRelayStateV2 || return 1
    profile=$(jq -c --arg id "${profileId}" 'first(.profiles[] | select(.id == $id))' "${relayStateFile}") || return 1
    if ! relayProfileSupportsGuard "${profile}"; then
        echoContent red " ---> 出口IP守护仅支持 SOCKS5 / HTTP / HTTPS 上游"
        return 1
    fi
    echoContent yellow " ---> 正在通过上游探测当前出口IP..."
    if ! detectedIp=$(probeRelayExitIp "${configPath}$(jq -r '.outboundFile' <<<"${profile}")"); then
        echoContent red " ---> 无法通过该上游探测出口IP，未启用守护（请确认上游可用且本机已安装 curl）"
        return 1
    fi
    echoContent green " ---> 当前出口IP: ${detectedIp}"
    read -r -p "预期出口IP[回车使用 ${detectedIp}]:" expectedIp
    expectedIp=${expectedIp:-${detectedIp}}
    if ! isIPv4Address "${expectedIp}"; then
        echoContent red " ---> 请输入有效的 IPv4 地址"
        return 1
    fi
    echoContent yellow "1.每 6 小时检查一次"
    echoContent yellow "2.每 12 小时检查一次"
    read -r -p "请选择[默认:1]:" intervalChoice
    case ${intervalChoice:-1} in
        1) interval=6 ;;
        2) interval=12 ;;
        *)
            echoContent red " ---> 请输入 1-2"
            return 1
            ;;
    esac
    if [[ "${expectedIp}" != "${detectedIp}" ]]; then
        blocked=true
        reason="出口IP已变为 ${detectedIp}"
    fi
    wasBlocked=$(jq -r '.guard.blocked // false' <<<"${profile}")
    newState=$(jq -c --arg id "${profileId}" --arg expectedIp "${expectedIp}" --argjson interval "${interval}" \
        --argjson blocked "${blocked}" --arg reason "${reason}" --arg lastIp "${detectedIp}" --argjson now "$(date +%s)" '
        .profiles |= map(if .id == $id then
            .guard = {enabled:true,expectedIp:$expectedIp,intervalHours:$interval,blocked:$blocked,reason:$reason,
                      lastIp:$lastIp,lastChecked:$now}
        else . end)' "${relayStateFile}") || return 1
    commitRelayChange "设置出口IP守护" writeRelayState "${newState}" || return 1
    if [[ "${wasBlocked}" != "${blocked}" ]]; then
        restartXray || return 1
    fi
    echoContent green " ---> 出口IP守护已启用: 预期 ${expectedIp}，每 ${interval} 小时检查一次"
    if [[ "${blocked}" == "true" ]]; then
        echoContent yellow " ---> 当前出口IP与预期不符，该上游已阻断，待出口IP恢复后自动解除"
    fi
}

disableRelayGuard() {
    local profileId=$1 wasBlocked newState
    ensureRelayStateV2 || return 1
    if ! jq -e --arg id "${profileId}" 'any(.profiles[]; .id == $id and .guard.enabled == true)' "${relayStateFile}" >/dev/null; then
        echoContent yellow " ---> 该上游未启用出口IP守护"
        return 0
    fi
    wasBlocked=$(jq -r --arg id "${profileId}" 'first(.profiles[] | select(.id == $id)).guard.blocked // false' "${relayStateFile}")
    newState=$(jq -c --arg id "${profileId}" '.profiles |= map(if .id == $id then del(.guard) else . end)' "${relayStateFile}") || return 1
    commitRelayChange "关闭出口IP守护" writeRelayState "${newState}" || return 1
    if [[ "${wasBlocked}" == "true" ]]; then
        restartXray || return 1
    fi
    echoContent green " ---> 出口IP守护已关闭"
}

manageRelayGuard() {
    local choice
    echoContent skyBlue "\n--------------------- 出口IP守护 ---------------------"
    echoContent yellow "# 定时通过上游查询出口IP；IP 变化或上游掉线时阻断该上游的全部入口，"
    echoContent yellow "# 客户端直接连接失败，出口IP恢复后自动解除。仅支持 SOCKS5 / HTTP / HTTPS 上游"
    echoContent yellow "1.启用/修改守护"
    echoContent yellow "2.关闭守护"
    echoContent yellow "3.立即检查全部守护"
    echoContent yellow "0.返回上一级"
    echoContent yellow "00.返回主菜单"
    read -r -p "请选择:" choice
    case ${choice} in
        1) selectRelayGuardProfile && withRelayLock configureRelayGuard "${relayGuardSelectedId}" ;;
        2) selectRelayGuardProfile && withRelayLock disableRelayGuard "${relayGuardSelectedId}" ;;
        3)
            if jq -e 'any(.profiles[]?; .guard.enabled == true)' "${relayStateFile}" >/dev/null 2>&1; then
                checkRelayExitIps force
            else
                echoContent yellow " ---> 没有启用守护的上游"
            fi
            ;;
        0 | 00) menuNavigate "${choice}" ;;
        *) echoContent red " ---> 请输入 0-3 或 00" ;;
    esac
}

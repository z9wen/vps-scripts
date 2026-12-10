#!/usr/bin/env bash

# Globals are shared with the sourced modules, which ShellCheck cannot see.
# shellcheck disable=SC2034,SC2154

set -euo pipefail

testDirectory=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "${testDirectory}/load_modules.sh"

temporaryDirectory=$(mktemp -d /tmp/xray-relay-selectors-test.XXXXXX)
trap 'rm -rf "${temporaryDirectory}"' EXIT

configPath="${temporaryDirectory}/"
relayStateFile="${temporaryDirectory}/relay_config.json"

echoContent() {
    :
}

jq -n '
{
    version:2,
    profiles:[
        {
            id:"oracle",
            name:"oracle",
            source:"manual",
            inboundTags:["VLESSTCP"],
            users:[],
            outboundTag:"relay_profile_oracle",
            outboundFile:"relay_oracle_outbound.json",
            tcp:{mode:"relay",protocol:"hysteria2",label:"Hysteria2 + TLS + QUIC",address:"oracle.example.com",port:"8443",bbrProfile:"standard"},
            udp:{mode:"shared",protocol:"hysteria2",label:"Hysteria2 + TLS + QUIC",address:"oracle.example.com",port:"8443",bbrProfile:"standard"}
        },
        {
            id:"us",
            name:"us",
            source:"subscription",
            inboundTags:["Hysteria2"],
            users:[],
            outboundTag:"relay_profile_us",
            outboundFile:"relay_us_outbound.json",
            subscription:{format:"sing-box-json",url:"https://example.com/subscription.json",selectedTag:"us-home"},
            tcp:{mode:"relay",protocol:"shadowsocks",label:"Shadowsocks (aes-256-gcm)",address:"us-home.example.com",port:"39488",bbrProfile:""},
            udp:{mode:"shared",protocol:"shadowsocks",label:"Shadowsocks (aes-256-gcm)",address:"us-home.example.com",port:"39488",bbrProfile:""}
        }
    ]
}' >"${relayStateFile}"

jq -n '
{
    routing:{
        domainStrategy:"AsIs",
        rules:[
            {type:"field",domain:["geosite:private"],outboundTag:"direct"}
        ]
    }
}' >"${configPath}09_routing.json"

jq -n '{inbounds:[{tag:"VLESSTCP",protocol:"vless",settings:{clients:[
    {id:"22222222-2222-4222-8222-222222222222",email:"cn2-VLESS_TCP/TLS_Vision"},
    {id:"11111111-1111-4111-8111-111111111111",email:"vision_us2us-home-VLESS_TCP/TLS_Vision"}
]}}]}' >"${configPath}02_VLESS_TCP_inbounds.json"

jq -n '{inbounds:[{tag:"Hysteria2",protocol:"hysteria",settings:{version:2,clients:[
    {auth:"22222222-2222-4222-8222-222222222222",email:"cn2-Hysteria2"}
]},streamSettings:{network:"hysteria",security:"tls"}}]}' >"${configPath}05_hysteria2_inbounds.json"

# UUIDs of the same Vision inbound must be listed separately and can be multi-selected together with a Hysteria2 auth.
buildRelayTargetChoices
jq -e '
    length == 5 and
    .[1].selector.users == ["cn2-VLESS_TCP/TLS_Vision"] and
    .[2].selector.users == ["vision_us2us-home-VLESS_TCP/TLS_Vision"] and
    .[4].selector.users == ["cn2-Hysteria2"]
' <<<"${relayTargetChoices}" >/dev/null
selectRelayTargets <<<"3,5" >/dev/null
jq -e '
    . == [
        {inboundTags:["VLESSTCP"],users:["vision_us2us-home-VLESS_TCP/TLS_Vision"]},
        {inboundTags:["Hysteria2"],users:["cn2-Hysteria2"]}
    ]
' <<<"${relaySelectedSelectors}" >/dev/null

ensureRelayStateV2

jq -e '
    (.profiles | length) == 2 and
    all(.profiles[]; (.selectors | length) == 1) and
    all(.profiles[]; has("inboundTags") | not) and
    all(.profiles[]; has("users") | not)
' "${relayStateFile}" >/dev/null

visionToUsSelector='{"inboundTags":["VLESSTCP"],"users":["vision_jp2us-VLESS_TCP/TLS_Vision"]}'

# Multiple selectors should be appended to the same upstream atomically.
multiSelectors='[{"inboundTags":["VLESSTCP"],"users":["vision_jp2us-VLESS_TCP/TLS_Vision"]},{"inboundTags":["Hysteria2"],"users":["cn2-Hysteria2"]}]'
multiState=$(buildRelayStateWithSelectors "us" "${multiSelectors}")
jq -e '
    (first(.profiles[] | select(.id == "us")).selectors | any(.users == ["vision_jp2us-VLESS_TCP/TLS_Vision"])) and
    (first(.profiles[] | select(.id == "us")).selectors | any(.users == ["cn2-Hysteria2"]))
' <<<"${multiState}" >/dev/null

# When adding a rule, an already configured us upstream can be selected directly.
selectRelayDestination <<<"2" >/dev/null
[[ "${relayUseExistingProfile}" == "true" ]]
[[ "${relaySelectedDestinationId}" == "us" ]]

# The whole-Vision-inbound rule of oracle is only a fallback and must not prevent a more specific account rule from binding to us.
relayTargetsAvailable "${visionToUsSelector}" "us" </dev/null

updatedState=$(buildRelayStateWithSelectors "us" "[${visionToUsSelector}]")
writeRelayState "${updatedState}"

jq -e '
    (.profiles | length) == 2 and
    (first(.profiles[] | select(.id == "oracle")).selectors ==
        [{inboundTags:["VLESSTCP"],users:[]}]) and
    (first(.profiles[] | select(.id == "us")).selectors ==
        [
            {inboundTags:["Hysteria2"],users:[]},
            {inboundTags:["VLESSTCP"],users:["vision_jp2us-VLESS_TCP/TLS_Vision"]}
        ]) and
    (first(.profiles[] | select(.id == "us")).subscription.selectedTag == "us-home")
' "${relayStateFile}" >/dev/null

showRelayConfig >/dev/null
rebuildRelayRouting

# The exact-account rule must come before oracle's whole-Vision-inbound rule.
jq -e '
    .routing.rules[0] == {
        type:"field",
        inboundTag:["VLESSTCP"],
        network:"tcp",
        outboundTag:"relay_profile_us",
        user:["vision_jp2us-VLESS_TCP/TLS_Vision"]
    } and
    .routing.rules[1] == {
        type:"field",
        inboundTag:["VLESSTCP"],
        network:"udp",
        outboundTag:"relay_profile_us",
        user:["vision_jp2us-VLESS_TCP/TLS_Vision"]
    } and
    .routing.rules[2].inboundTag == ["VLESSTCP"] and
    .routing.rules[2].outboundTag == "relay_profile_oracle" and
    (.routing.rules[2] | has("user") | not) and
    .routing.rules[4].inboundTag == ["Hysteria2"] and
    .routing.rules[4].outboundTag == "relay_profile_us" and
    .routing.rules[6].outboundTag == "direct"
' "${configPath}09_routing.json" >/dev/null

# When the whole Vision inbound is reassigned to us, oracle and the redundant per-account exceptions should be removed.
wholeVisionSelector='{"inboundTags":["VLESSTCP"],"users":[]}'
updatedState=$(buildRelayStateWithSelectors "us" "[${wholeVisionSelector}]")
writeRelayState "${updatedState}"

jq -e '
    (.profiles | length) == 1 and
    .profiles[0].id == "us" and
    (.profiles[0].selectors | length) == 2 and
    (.profiles[0].selectors | any(.inboundTags == ["Hysteria2"] and .users == [])) and
    (.profiles[0].selectors | any(.inboundTags == ["VLESSTCP"] and .users == []))
' "${relayStateFile}" >/dev/null

# --- plain proxy upstreams ----------------------------------------------------
# Input order: address, port, username, [password], [SNI].
proxyOutbound="${temporaryDirectory}/proxy_outbound.json"

buildRelayOutbound relay_socks "${proxyOutbound}" true 6 <<<$'198.51.100.7\n\nalice\nsecret'
[[ "${relayBuiltProtocol}" == socks5 && "${relayBuiltPort}" == 1080 ]]
jq -e '.outbounds[0] | .tag == "relay_socks" and .protocol == "socks" and (has("streamSettings") | not) and
    .settings.servers == [{address:"198.51.100.7",port:1080,users:[{user:"alice",pass:"secret"}]}]
' "${proxyOutbound}" >/dev/null

buildRelayOutbound relay_http "${proxyOutbound}" false 7 <<<$'proxy.example\n3128\n'
[[ "${relayBuiltProtocol}" == http ]]
jq -e '.outbounds[0] | .protocol == "http" and (has("streamSettings") | not) and
    .settings.servers == [{address:"proxy.example",port:3128}]
' "${proxyOutbound}" >/dev/null

buildRelayOutbound relay_https "${proxyOutbound}" false 8 <<<$'proxy.example\n\nbob\npw\n'
[[ "${relayBuiltProtocol}" == https && "${relayBuiltPort}" == 443 ]]
jq -e '.outbounds[0] | .protocol == "http" and
    .settings.servers[0].users == [{user:"bob",pass:"pw"}] and
    .streamSettings.security == "tls" and .streamSettings.tlsSettings.serverName == "proxy.example"
' "${proxyOutbound}" >/dev/null

echo "relay selector tests passed"

# Status display
showInstallStatus() {
    if [[ -n "${coreInstallType}" ]]; then
        if [[ -n $(pgrep -f "xray/xray") ]]; then
            echoContent yellow "\n核心: Xray-core[运行中]"
        else
            echoContent yellow "\n核心: Xray-core[未运行]"
        fi
        # Read the protocol types
        readInstallProtocolType

        if [[ -n ${currentInstallProtocolType} ]]; then
            echoContent yellow "已安装协议: \c"
        fi
        if echo ${currentInstallProtocolType} | grep -q ",0,"; then
            echoContent yellow "VLESS+TCP[TLS_Vision] \c"
        fi

        if hasProtocol "${currentInstallProtocolType}" 1; then
            echoContent yellow "VLESS+WS[TLS,已弃用] \c"
        fi

        if hasProtocol "${currentInstallProtocolType}" 14; then
            echoContent yellow "VLESS+XHTTP[TLS] \c"
        fi
        if hasProtocol "${currentInstallProtocolType}" 6; then
            echoContent yellow "Hysteria2 \c"
        fi
        if hasProtocol "${currentInstallProtocolType}" 3; then
            echoContent yellow "VLESS+Reality+Vision \c"
        fi
        if hasProtocol "${currentInstallProtocolType}" 12; then
            echoContent yellow "VLESS+XHTTP+Reality \c"
        fi
    fi
}
# Cron job check
cronFunction() {
    if [[ "${cronName}" == "RenewTLS" ]]; then
        renewalTLS
        exit 0
    elif [[ "${cronName}" == "UpdateGeo" ]]; then
        updateGeoSite >>/opt/xray-agent/crontab_updateGeoSite.log
        echoContent green " ---> geo更新日期:$(date "+%F %H:%M:%S")" >>/opt/xray-agent/crontab_updateGeoSite.log
        exit 0
    elif [[ "${cronName}" == "UpdateRelay" ]]; then
        updateRelaySubscription
        exit $?
    elif [[ "${cronName}" == "CheckRelay" ]]; then
        echo "出口IP守护检查: $(date "+%F %H:%M:%S")"
        checkRelayExitIps
        exit $?
    fi
}
# Main menu
# Menu navigation. Menus directly under the main menu offer "0.返回主菜单";
# deeper ones offer "0.返回上一级" and "00.返回主菜单". A menu reports the choice
# in menuNav and returns:
#   up   - show the calling menu again
#   main - unwind to the main menu
# Empty means an action ran: the script ends with its status, as before.
menuNavigate() {
    case "$1" in
        0) menuNav=up ;;
        00) menuNav=main ;;
        *) return 1 ;;
    esac
}

# For a looping menu, right after calling a submenu: true when the submenu
# asked for this menu to be shown again.
menuShowAgain() {
    [[ "${menuNav}" == "up" ]] || return 1
    menuNav=
}

menu() {
    cd "$HOME" || exit
    local menuStatus
    while true; do
        menuNav=
        echoContent red "\n=============================================================="
        echoContent green "当前版本：v__XRAY_AGENT_VERSION__"
        echoContent green "描述：Xray 一键安装管理脚本\c"
        showInstallStatus
        echoContent skyBlue "快捷命令：xraya"
        echoContent skyBlue "-------------------------安装---------------------------------"
        if [[ -n "${coreInstallType}" ]]; then
            echoContent yellow "1.重新安装推荐组合"
        else
            echoContent yellow "1.安装推荐组合[Vision + XHTTP + Reality + Hysteria2]"
        fi
        echoContent yellow "2.自选协议安装"
        echoContent skyBlue "-------------------------管理---------------------------------"
        echoContent yellow "3.账号管理"
        echoContent yellow "4.订阅管理"
        echoContent yellow "5.中转管理（链式代理）"
        echoContent yellow "6.协议设置[Reality / Hysteria2 / 额外端口]"
        echoContent yellow "7.分流工具"
        echoContent yellow "8.伪装站与证书"
        echoContent skyBlue "-------------------------维护---------------------------------"
        echoContent yellow "9.Xray版本管理"
        echoContent yellow "10.更新脚本"
        echoContent yellow "11.卸载脚本"
        echoContent yellow "0.退出"
        echoContent red "=============================================================="
        mkdirTools
        aliasInstall
        # End of input must end the script, not spin the loop.
        read -r -p "请选择:" selectInstallType || exit 0
        case ${selectInstallType} in
            1) installRecommended ;;
            2) customXrayInstall ;;
            3)
                manageAccount 1
                menuNav=main
                ;;
            4)
                manageSubscriptions
                menuNav=main
                ;;
            5)
                manageRelay 1
                menuNav=main
                ;;
            6) protocolSettingsMenu ;;
            7) routingToolsMenu 1 ;;
            8) siteAndCertificateMenu ;;
            9) coreVersionManageMenu 1 ;;
            10) updateXrayAgent 1 ;;
            11) unInstall 1 ;;
            0) exit 0 ;;
            *)
                echoContent red " ---> 请输入 0-11"
                menuNav=main
                ;;
        esac
        menuStatus=$?
        [[ -n "${menuNav}" ]] || return "${menuStatus}"
    done
}

protocolSettingsMenu() {
    local selection status
    while true; do
        echoContent skyBlue "\n-------------------------协议设置-----------------------------"
        echoContent yellow "1.Reality管理[更换目标网站/密钥]"
        echoContent yellow "2.Hysteria2管理[拥塞控制]"
        echoContent yellow "3.额外端口[多端口转发到主端口]"
        echoContent yellow "0.返回主菜单"
        read -r -p "请选择:" selection || exit 0
        case ${selection} in
            1)
                manageReality 1
                return
                ;;
            2)
                manageHysteria2
                # Nothing to manage (not installed): stay in this menu.
                [[ -n "${menuNav}" ]] || menuNav=up
                ;;
            3) addCorePort 1 ;;
            0)
                menuNav=main
                return 0
                ;;
            *)
                echoContent red " ---> 请输入 0-3"
                continue
                ;;
        esac
        status=$?
        menuShowAgain || return "${status}"
    done
}

siteAndCertificateMenu() {
    local selection status
    while true; do
        echoContent skyBlue "\n-------------------------伪装站与证书-------------------------"
        echoContent yellow "1.更换伪装站"
        echoContent yellow "2.检查/续签证书"
        echoContent yellow "0.返回主菜单"
        read -r -p "请选择:" selection || exit 0
        case ${selection} in
            1) updateNginxBlog 1 ;;
            2)
                renewalTLS 1
                return
                ;;
            0)
                menuNav=main
                return 0
                ;;
            *)
                echoContent red " ---> 请输入 0-2"
                continue
                ;;
        esac
        status=$?
        menuShowAgain || return "${status}"
    done
}

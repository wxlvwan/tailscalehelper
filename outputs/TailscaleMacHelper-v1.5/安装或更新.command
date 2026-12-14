#!/bin/zsh
set -eu
cd "${0:A:h}"
source_app="$PWD/Tailscale直连助手.app"
install_root="$HOME/Applications"
install_app="$install_root/Tailscale直连助手.app"
if [[ ! -d "$source_app" ]]; then
    print '没有找到应用，请完整解压后运行。'
    exit 1
fi
if /usr/bin/pgrep -x TailscaleDirectHelper >/dev/null; then
    print '请先从助手窗口或菜单栏退出旧助手，再重新运行安装；Tailscale无需退出。'
    exit 1
fi
mkdir -p "$install_root"
if [[ "$source_app" == "$install_app" ]]; then
    open "$install_app"
    exit 0
fi
stage_app="$install_root/.Tailscale直连助手-$(uuidgen).app"
backup_app=""
cleanup_install() {
    local install_code=$?
    if (( install_code != 0 )); then
        if [[ ! -e "$install_app" && -n "$backup_app" && -e "$backup_app" ]]; then mv "$backup_app" "$install_app"; fi
        if [[ -d "$stage_app" ]]; then rm -rf "$stage_app"; fi
    fi
}
trap cleanup_install EXIT
/usr/bin/ditto "$source_app" "$stage_app"
/usr/bin/codesign --verify --deep --strict "$stage_app"
if [[ -e "$install_app" ]]; then
    backup_root="$HOME/Library/Application Support/TailscaleDirectHelper/Backups"
    mkdir -p "$backup_root"
    backup_app="$backup_root/Tailscale直连助手-$(date +%Y%m%d-%H%M%S)-$(uuidgen).app"
    mv "$install_app" "$backup_app"
fi
mv "$stage_app" "$install_app"
print "已安装到：$install_app"
print '已保留旧版备份；正在打开固定位置的新版。'
open "$install_app"

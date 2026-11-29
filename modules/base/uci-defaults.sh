#!/bin/sh
# 首次开机自动应用基础系统配置（由 build.sh 渲染变量并注入 /etc/uci-defaults/）

# 主机名
if [ -n "${HOSTNAME}" ]; then
  uci set system.@system[0].hostname="${HOSTNAME}"
fi

# 时区
if [ -n "${TIMEZONE}" ]; then
  uci set system.@system[0].timezone="${TIMEZONE}"
fi
if [ -n "${ZONENAME}" ]; then
  uci set system.@system[0].zonename="${ZONENAME}"
fi
uci commit system

# LuCI 界面语言
if [ -n "${LUCI_LANG}" ] && uci -q get luci.main >/dev/null 2>&1; then
  uci set luci.main.lang="${LUCI_LANG}"
  uci commit luci
fi

# LAN 口静态 IP 与子网掩码（留空则保持官方默认 192.168.1.1）
if [ -n "${LAN_IP}" ]; then
  uci set network.lan.ipaddr="${LAN_IP}"
  if [ -n "${LAN_NETMASK}" ]; then
    uci set network.lan.netmask="${LAN_NETMASK}"
  fi
  uci commit network
fi

# 可选：写入预设的 root 密码哈希（来自 secrets.env，使用单引号防止 $6$ 被 sh 展开）
if [ -n '${ROOT_PASSWORD_HASH}' ]; then
  sed -i 's|^root:[^:]*:|root:${ROOT_PASSWORD_HASH}:|' /etc/shadow
fi

exit 0

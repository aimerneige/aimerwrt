#!/bin/sh
# 首次开机自动配置 WireGuard 服务端接口（仅在 secrets.env / target.env 中设置了 WG_PRIVATE_KEY 时生效）

if [ -n '${WG_PRIVATE_KEY}' ]; then
  WG_IF="${WG_INTERFACE}"
  WG_PORT_VAL="${WG_LISTEN_PORT}"
  WG_ADDR_VAL="${WG_ADDRESS}"

  uci set "network.${WG_IF}=interface"
  uci set "network.${WG_IF}.proto=wireguard"
  uci set "network.${WG_IF}.private_key=${WG_PRIVATE_KEY}"
  uci set "network.${WG_IF}.listen_port=${WG_PORT_VAL}"
  uci -q delete "network.${WG_IF}.addresses"
  uci add_list "network.${WG_IF}.addresses=${WG_ADDR_VAL}"
  uci commit network

  # 将 WireGuard 接口加入 lan 防火墙区域，并在 wan 放行对应 UDP 端口
  uci add_list firewall.@zone[0].network="${WG_IF}"

  uci set "firewall.allow_${WG_IF}=rule"
  uci set "firewall.allow_${WG_IF}.name=Allow-WireGuard-${WG_IF}"
  uci set "firewall.allow_${WG_IF}.src=wan"
  uci set "firewall.allow_${WG_IF}.dest_port=${WG_PORT_VAL}"
  uci set "firewall.allow_${WG_IF}.proto=udp"
  uci set "firewall.allow_${WG_IF}.target=ACCEPT"
  uci commit firewall
fi

exit 0

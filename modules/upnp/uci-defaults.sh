#!/bin/sh
# 启用 UPnP 服务（当启用 upnp 模块时默认开启）

if uci -q get upnpd.config >/dev/null 2>&1; then
  uci set upnpd.config.enabled='1'
  uci set upnpd.config.enable_natpmp='1'
  uci set upnpd.config.enable_upnp='1'
  uci set upnpd.config.igdv1='1'
  uci commit upnpd
fi

exit 0

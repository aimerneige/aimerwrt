#!/bin/sh
# 首次开机自动写入 SSH 公钥，并按需关闭密码登录

if [ -n '${SSH_PUBLIC_KEYS}' ]; then
  mkdir -p /etc/dropbear
  cat <<'__SSH_KEYS_EOF__' > /etc/dropbear/authorized_keys
${SSH_PUBLIC_KEYS}
__SSH_KEYS_EOF__
  chmod 0600 /etc/dropbear/authorized_keys

  if [ "${SSH_DISABLE_PASSWORD}" = "1" ]; then
    uci set dropbear.@dropbear[0].PasswordAuth='off'
    uci set dropbear.@dropbear[0].RootPasswordAuth='off'
    uci commit dropbear
  fi
fi

exit 0

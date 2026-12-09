#!/bin/bash
# 把中继部署到你自己的服务器（Debian / Ubuntu，需要 root 和 python3）。
#   remote/deploy.sh root@1.2.3.4 [端口，默认 8443]
# 做的事：
#   1. 把 relay.py 和手机网页（remote/web + Convoy 的聊天页）拷到 /opt/convoy-relay
#   2. 第一次部署时生成中继主人的口令，存在服务器 /etc/convoy-relay/token；
#      授权的人（邀请码、绑定的 Mac）存在 /var/lib/convoy-relay/people.json，在主人的 Convoy 里管理
#   3. 用 systemd 跑成常驻服务 convoy-relay，崩了自动拉起
#   4. 证书：设了 CONVOY_LE_AGREE=1（表示同意 Let's Encrypt 订户协议）时，给服务器 IP 申请 Let's Encrypt
#      证书（6 天短期证书），并加一个每 12 小时检查一次的定时任务自动续期；需要 80 端口空着。
#      不设的话，自己把证书放到 /etc/convoy-relay/cert.pem 和 key.pem。证书文件更新后中继自动换上，不用重启
# 最后打印要填进 Convoy 的中继地址和口令。
set -euo pipefail
cd "$(dirname "$0")/.."
HOST="${1:?用法: remote/deploy.sh root@服务器 [端口]}"
PORT="${2:-8443}"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/web"
cp remote/relay/relay.py remote/relay/acme_ip.py "$STAGE/"
cp remote/web/* "$STAGE/web/"
cp Resources/chat.html Resources/marked.umd.js Resources/markdown.js Resources/*.woff2 "$STAGE/web/"

ssh "$HOST" 'mkdir -p /opt/convoy-relay /etc/convoy-relay && chmod 700 /etc/convoy-relay'
# 不依赖服务器上装 rsync：打包传过去，整个替换
COPYFILE_DISABLE=1 tar --no-xattrs -C "$STAGE" -czf - . | ssh "$HOST" 'rm -rf /opt/convoy-relay.new && mkdir -p /opt/convoy-relay.new && tar -C /opt/convoy-relay.new -xzf - && rm -rf /opt/convoy-relay && mv /opt/convoy-relay.new /opt/convoy-relay'

ssh "$HOST" PORT="$PORT" bash -s <<'EOF'
set -e
[ -s /etc/convoy-relay/token ] || (python3 -c 'import secrets; print(secrets.token_urlsafe(24))' > /etc/convoy-relay/token && chmod 600 /etc/convoy-relay/token)
cat > /etc/systemd/system/convoy-relay.service <<UNIT
[Unit]
Description=Convoy phone remote relay
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/bin/sh -c 'exec /usr/bin/python3 /opt/convoy-relay/relay.py --port ${PORT} --web /opt/convoy-relay/web --cert /etc/convoy-relay/cert.pem --key /etc/convoy-relay/key.pem --token "\$(cat /etc/convoy-relay/token)" --state /var/lib/convoy-relay'
StateDirectory=convoy-relay
StateDirectoryMode=0700
Restart=always
RestartSec=2
DynamicUser=no
NoNewPrivileges=yes
ProtectSystem=strict
ReadOnlyPaths=/opt/convoy-relay /etc/convoy-relay
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
UNIT
# 开着 ufw 防火墙的话，放行中继端口
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow ${PORT}/tcp comment 'Convoy phone remote relay' >/dev/null
fi
systemctl daemon-reload
systemctl enable convoy-relay >/dev/null 2>&1
systemctl restart convoy-relay
sleep 1
systemctl is-active convoy-relay
EOF

IP=$(ssh "$HOST" "ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p'")

if [ "${CONVOY_LE_AGREE:-}" = "1" ]; then
  ssh "$HOST" IP="$IP" bash -s <<'EOF'
set -e
cat > /etc/systemd/system/convoy-relay-cert.service <<UNIT
[Unit]
Description=Renew the Convoy relay IP certificate
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /opt/convoy-relay/acme_ip.py --ip ${IP} --dir /etc/convoy-relay --agree
UNIT
cat > /etc/systemd/system/convoy-relay-cert.timer <<UNIT
[Unit]
Description=Check the Convoy relay certificate twice a day

[Timer]
OnBootSec=2min
OnUnitActiveSec=12h
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now convoy-relay-cert.timer >/dev/null 2>&1
systemctl start convoy-relay-cert.service
journalctl -u convoy-relay-cert.service -n 5 --no-pager -o cat
EOF
fi
echo
echo "中继地址：https://$IP:$PORT"
echo "中继口令：$(ssh "$HOST" cat /etc/convoy-relay/token)"
echo "在 Convoy 侧栏顶部点手机图标，把这两项填进去。"

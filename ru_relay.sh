#!/usr/bin/env bash
# ============================================================
#  ru_relay.sh — сервер-посредник: принимает по IPv4, передаёт на ноду по IPv6
#
#   клиент ──IPv4──► ЭТОТ сервер ──IPv6──► нода Remnawave ──► интернет
#   панель ──IPv4──► ЭТОТ сервер ──IPv6──► Node Port ноды
#
#  Трафик не расшифровывается: порты просто пробрасываются (nginx stream, TCP и UDP).
#  Запуск (от root):  bash ru_relay.sh
#  Повторный запуск безопасен — настройки перезаписываются.
#  Вопросы можно пропустить переменными: NODE_IP6, TCP_PORTS="443 444 6437", UDP_PORTS="8443",
#   NODE_PORT=2222, API_LISTEN=2222, PANEL (домен или IPv4), ASSUME_YES=1
#   Другой внешний порт: "ВНЕШНИЙ:НА_НОДЕ", например TCP_PORTS="8443:443"
# ============================================================
set -Eeuo pipefail

DIR=/etc/vpn-relay
ANSWERS=$DIR/answers   # ответы прошлого запуска, хранятся только на этом сервере
CONF=$DIR/nginx.conf
UNIT=/etc/systemd/system/vpn-relay.service

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BOLD='\033[1m'; RESET='\033[0m'
ok()   { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn() { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
die()  { echo -e "${RED}[ОШИБКА]${RESET}  $1" >&2; if [[ -n "${2:-}" ]]; then echo -e "${YELLOW}[РЕШЕНИЕ]${RESET} $2" >&2; fi; exit 1; }
trap 'echo -e "${RED}[ОШИБКА]${RESET} строка $LINENO: $BASH_COMMAND" >&2' ERR

[[ $EUID -eq 0 ]] || die "Скрипт запущен не от root." "sudo bash ru_relay.sh"

ask() { # ask <var> <вопрос> <по умолчанию>
    local v
    if [[ -n "${!1+x}" ]]; then return 0; fi
    while true; do
        read -rp "$2${3:+ [$3]}: " v </dev/tty
        v="${v:-$3}"
        if [[ -n "$v" ]]; then break; fi
        warn "Значение не может быть пустым."
    done
    printf -v "$1" '%s' "$v"
}
valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
tcp_ok()     { timeout 6 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null; }

# Прошлые ответы — подсказки по умолчанию (Enter — оставить)
OLD_NODE_IP6=""; OLD_TCP_PORTS="443 444 6437"; OLD_UDP_PORTS="8443"; OLD_NODE_PORT="2222"; OLD_PANEL=""
# shellcheck disable=SC1090
if [[ -f "$ANSWERS" ]]; then source "$ANSWERS"; fi
ask NODE_IP6  "IPv6 зарубежной ноды" "$OLD_NODE_IP6"
ask TCP_PORTS "TCP-порты VLESS через пробел" "$OLD_TCP_PORTS"
ask UDP_PORTS "UDP-порты Hysteria2 («-» — не нужны)" "$OLD_UDP_PORTS"
ask NODE_PORT "Node Port ноды" "$OLD_NODE_PORT"
ask PANEL     "Домен или IPv4 панели" "$OLD_PANEL"
if [[ "$UDP_PORTS" == - ]]; then UDP_PORTS=""; fi

NODE_IP6="${NODE_IP6//[\[\] ]/}"
[[ "$NODE_IP6" =~ ^[0-9a-fA-F:]+$ && "$NODE_IP6" == *:*:* && -n "$(getent ahostsv6 "$NODE_IP6" || true)" ]] \
    || die "Это не IPv6-адрес: $NODE_IP6"
PANEL_IP="$(getent ahostsv4 "$PANEL" | awk 'NR==1{print $1}' || true)"
[[ -n "$PANEL_IP" ]] || die "Не удалось узнать IPv4 панели: $PANEL" "Укажи IP панели цифрами."
valid_port "$NODE_PORT" || die "Некорректный Node Port: $NODE_PORT"

# ── Проверка IPv6 на этом сервере ────────────────────────────
MY_IP6="$(ip -6 route get "$NODE_IP6" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)"
[[ -n "$MY_IP6" && "$MY_IP6" != fe80* ]] || die "На этом сервере не настроен IPv6 — до ноды не дойти." \
    "Проверь: ip -6 addr ; ip -6 route. Адрес и шлюз IPv6 есть в карточке VPS у хостера."
MY_IP4="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)"
ok "Этот сервер: IPv4 ${MY_IP4:-?}, IPv6 $MY_IP6"

# ── Порты ────────────────────────────────────────────────────
# Порт свободен или занят нашим же посредником (повторный запуск)
relay_pids() { systemctl show -p ControlGroup --value vpn-relay 2>/dev/null | while read -r g; do if [[ -n "$g" ]]; then cat "/sys/fs/cgroup$g/cgroup.procs" 2>/dev/null || true; fi; done; }
OURS="$(relay_pids || true)"
port_owner() { # port_owner tcp|udp <порт> → имя чужой программы
    local f=t line pid; if [[ $1 == udp ]]; then f=u; fi
    line="$(ss -Hlnp$f "( sport = :$2 )" 2>/dev/null || true)"
    if [[ -z "$line" ]]; then return 0; fi
    pid="$(grep -o 'pid=[0-9]*' <<<"$line" | head -n1 | cut -d= -f2 || true)"
    if [[ -n "$pid" ]] && grep -qx "$pid" <<<"$OURS"; then return 0; fi
    grep -o '"[^"]*"' <<<"$line" | head -n1 | tr -d '"' || echo "неизвестная программа"
}
if [[ -z "${API_LISTEN:-}" ]]; then
    API_LISTEN=$NODE_PORT
    # Если на этом сервере уже есть своя нода на 2222 — берём следующий свободный порт
    while [[ -n "$(port_owner tcp "$API_LISTEN")" ]]; do API_LISTEN=$((API_LISTEN + 1)); done
fi
declare -A SEEN=()
SERVERS=""
add() { # add tcp|udp <внешний> <на ноде> [api]
    local own; valid_port "$2" && valid_port "$3" || die "Некорректный порт: $2:$3"
    if [[ -n "${SEEN[$1$2]:-}" ]]; then die "Порт $2/$1 указан дважды."; fi
    SEEN[$1$2]=1
    own="$(port_owner "$1" "$2")"
    if [[ -n "$own" ]]; then
        die "Порт $2/$1 на этом сервере занят программой «$own»." \
            "Если здесь стоит нода Remnawave и она не нужна: docker stop remnanode selfsteal-caddy && docker update --restart=no remnanode selfsteal-caddy. Иначе выбери другой внешний порт, например TCP_PORTS=\"8443:$3\"."
    fi
    if [[ $1 == tcp ]]; then
        SERVERS+="    server { listen $2 so_keepalive=on; proxy_pass [$NODE_IP6]:$3; proxy_timeout 1h; tcp_nodelay on;"
        if [[ "${4:-}" == api ]]; then SERVERS+=" allow $PANEL_IP; deny all;"; fi
    else
        SERVERS+="    server { listen $2 udp reuseport; proxy_pass [$NODE_IP6]:$3; proxy_timeout 3m;"
    fi
    SERVERS+=$' }\n'
}
for p in ${TCP_PORTS//,/ }; do add tcp "${p%%:*}" "${p##*:}"; done
for p in ${UDP_PORTS//,/ }; do add udp "${p%%:*}" "${p##*:}"; done
add tcp "$API_LISTEN" "$NODE_PORT" api

echo -e "\n${BOLD}Будет настроено:${RESET}"
echo "  TCP $TCP_PORTS → [$NODE_IP6]"
if [[ -n "$UDP_PORTS" ]]; then echo "  UDP $UDP_PORTS → [$NODE_IP6]"; fi
echo "  Панель $PANEL_IP → порт $API_LISTEN → [$NODE_IP6]:$NODE_PORT (других не пускает)"
if [[ "${ASSUME_YES:-}" != 1 ]]; then
    read -rp "Начинаем? [Y/n]: " go </dev/tty
    [[ "${go:-y}" =~ ^([Yy]|[Дд]) ]] || die "Отменено."
fi

# ── Установка ────────────────────────────────────────────────
HAD_NGINX=n; if command -v nginx >/dev/null; then HAD_NGINX=y; fi
if [[ $HAD_NGINX == n || ! -f /usr/lib/nginx/modules/ngx_stream_module.so ]]; then
    echo "Устанавливаю nginx..."
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    apt-get -o DPkg::Lock::Timeout=600 update -qq
    apt-get -o DPkg::Lock::Timeout=600 install -y -qq nginx libnginx-mod-stream >/dev/null
fi
# Обычный nginx (порт 80) не нужен, если его поставили мы; свой сайт пользователя не трогаем
if [[ $HAD_NGINX == n ]]; then systemctl disable --now nginx >/dev/null 2>&1 || true; fi

mkdir -p "$DIR"
printf 'OLD_NODE_IP6=%q\nOLD_TCP_PORTS=%q\nOLD_UDP_PORTS=%q\nOLD_NODE_PORT=%q\nOLD_PANEL=%q\n' \
    "$NODE_IP6" "$TCP_PORTS" "${UDP_PORTS:--}" "$NODE_PORT" "$PANEL" > "$ANSWERS"
chmod 600 "$ANSWERS"
if [[ -f "$CONF" ]]; then cp "$CONF" "$CONF.bak"; fi
cat > "$CONF" <<NGX
# Создан ru_relay.sh
load_module /usr/lib/nginx/modules/ngx_stream_module.so;
user www-data;
worker_processes auto;
worker_rlimit_nofile 65535;
pid /run/vpn-relay.pid;
error_log /var/log/vpn-relay.log error;
events { worker_connections 16384; }
stream {
    access_log off;
    proxy_connect_timeout 10s;
    proxy_buffer_size 32k;
${SERVERS}}
NGX
if ! nginx -t -c "$CONF" >/tmp/vpn-relay-test 2>&1; then
    cat /tmp/vpn-relay-test
    if [[ -f "$CONF.bak" ]]; then mv "$CONF.bak" "$CONF"; fi
    die "Конфиг не прошёл проверку, прежний возвращён." "Пришли вывод выше."
fi

cat > "$UNIT" <<UNITEOF
[Unit]
Description=IPv4 to IPv6 relay for VPN node
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/sbin/nginx -c $CONF -g "daemon off;"
ExecReload=/bin/kill -HUP \$MAINPID
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
UNITEOF

modprobe tcp_bbr 2>/dev/null || true
cat > /etc/sysctl.d/99-vpn-relay.conf <<'SYS'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
SYS
sysctl -p /etc/sysctl.d/99-vpn-relay.conf >/dev/null 2>&1 || true

# Firewall: только добавляем правила, если UFW уже включён (сам не включаем, чтобы не отрезать SSH)
if command -v ufw >/dev/null && grep -q 'Status: active' <<<"$(ufw status 2>/dev/null || true)"; then
    for p in ${TCP_PORTS//,/ }; do ufw allow "${p%%:*}/tcp" comment 'vpn-relay' >/dev/null; done
    for p in ${UDP_PORTS//,/ }; do ufw allow "${p%%:*}/udp" comment 'vpn-relay' >/dev/null; done
    ufw allow from "$PANEL_IP" to any port "$API_LISTEN" proto tcp comment 'vpn-relay panel' >/dev/null
    ok "Правила UFW добавлены."
fi

systemctl daemon-reload
systemctl enable vpn-relay >/dev/null 2>&1
systemctl restart vpn-relay
sleep 2
systemctl is-active --quiet vpn-relay || die "Посредник не запустился." "journalctl -u vpn-relay --no-pager | tail -20"
ok "Посредник запущен (служба vpn-relay, стартует сам после перезагрузки)."

# ── Проверка связи с нодой ───────────────────────────────────
echo -e "\n${BOLD}Связь с нодой по IPv6:${RESET}"
BAD=0
for p in "$NODE_PORT" ${TCP_PORTS//,/ }; do
    p="${p##*:}"
    if tcp_ok "$NODE_IP6" "$p"; then echo -e "  ${GREEN}✔${RESET} порт $p отвечает"
    else echo -e "  ${RED}✘${RESET} порт $p не отвечает"; BAD=1; fi
done
if (( BAD )); then
    warn "До установки ноды это нормально. После неё:"
    echo "    $NODE_PORT не отвечает — нода не запущена, или на ней не указан посредник $MY_IP6"
    echo "    443 и др. не отвечают, а $NODE_PORT отвечает — в панели ноде не назначен профиль"
    echo "    Проверить ещё раз: запусти этот скрипт снова."
fi

cat <<TXT

══════ ЧТО ДАЛЬШЕ ══════
1. На зарубежной ноде запусти node_setup.sh, IPv6 посредника: $MY_IP6
   Зайти на неё, если дома нет IPv6:  ssh -J root@${MY_IP4:-IPv4} root@$NODE_IP6
2. Панель → Nodes → эта нода:   Address ${MY_IP4:-IPv4 этого сервера}   Node Port $API_LISTEN
3. Панель → Hosts → каждый хост: Address ${MY_IP4:-IPv4 этого сервера}, порт из списка выше,
   SNI — домен зарубежной ноды (secure-web... для VLESS, secure-h2... для Hysteria2)
TXT

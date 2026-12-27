#!/usr/bin/env bash
# ============================================================
#  ru_relay.sh — сервер-посредник: принимает по IPv4, передаёт на ноду по IPv6
#
#   клиент ──IPv4──► ЭТОТ сервер ──IPv6──► нода 1, нода 2, нода 3 ... ──► интернет
#   панель ──IPv4──► ЭТОТ сервер ──IPv6──► Node Port каждой ноды
#
#  Трафик не расшифровывается: порты просто пробрасываются (nginx stream, TCP и UDP).
#  Нод может быть сколько угодно: один запуск = одна нода. Уже добавленные не прерываются.
#
#   bash ru_relay.sh             добавить ноду (или изменить: введи имя существующей)
#   bash ru_relay.sh list        показать все ноды, порты и связь с ними
#   bash ru_relay.sh del ИМЯ     удалить ноду
#
#  Внешние порты выбираются сами из свободных и потом не меняются. Задать вручную:
#   "ВНЕШНИЙ:НА_НОДЕ", например TCP_PORTS="8443:443".
#  Вопросы можно пропустить переменными: NODE_NAME, NODE_IP6, TCP_PORTS, UDP_PORTS,
#   NODE_PORT, API_LISTEN, PANEL, ASSUME_YES=1
# ============================================================
set -Eeuo pipefail

DIR=/etc/vpn-relay
NODES=/etc/vpn-relay/nodes   # по файлу на ноду, хранятся только на этом сервере
CONF=$DIR/nginx.conf
UNIT=/etc/systemd/system/vpn-relay.service

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BOLD='\033[1m'; RESET='\033[0m'
ok()   { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn() { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
die()  { echo -e "${RED}[ОШИБКА]${RESET}  $1" >&2; if [[ -n "${2:-}" ]]; then echo -e "${YELLOW}[РЕШЕНИЕ]${RESET} $2" >&2; fi; exit 1; }
trap 'echo -e "${RED}[ОШИБКА]${RESET} строка $LINENO: $BASH_COMMAND" >&2' ERR

[[ $EUID -eq 0 ]] || die "Скрипт запущен не от root." "sudo bash ru_relay.sh"
CMD="${1:-add}"
[[ "$CMD" =~ ^(add|list|del)$ ]] || die "Неизвестная команда: $CMD" "Доступны: без параметров, list, del ИМЯ"
mkdir -p "$NODES"; chmod 700 "$NODES"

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

# ── Сохранённые ноды ─────────────────────────────────────────
# Файл ноды: N_IP6 N_TCP N_UDP N_PORT N_API N_PANEL N_PANEL_IP; N_TCP/N_UDP — пары "внешний:на_ноде"
load() {
    N_IP6=""; N_TCP=""; N_UDP=""; N_PORT=""; N_API=""; N_PANEL=""; N_PANEL_IP=""
    # shellcheck disable=SC1090
    source "$NODES/$1"
}
names() { find "$NODES" -maxdepth 1 -type f -printf '%f\n' | sort; }
save() { # save <файл>
    printf 'N_IP6=%q\nN_TCP=%q\nN_UDP=%q\nN_PORT=%q\nN_API=%q\nN_PANEL=%q\nN_PANEL_IP=%q\n' \
        "$N_IP6" "$N_TCP" "$N_UDP" "$N_PORT" "$N_API" "$N_PANEL" "$N_PANEL_IP" > "$1"
    chmod 600 "$1"
}

# Перенос настройки из первой версии скрипта (одна нода без имени)
if [[ -f "$DIR/answers" && -f "$CONF" && -z "$(names)" ]]; then
    # shellcheck disable=SC1091
    source "$DIR/answers"
    full() { local x o=""; for x in $1; do o+="${x%%:*}:${x##*:} "; done; echo "${o% }"; }
    N_IP6="$OLD_NODE_IP6"; N_TCP="$(full "${OLD_TCP_PORTS//,/ }")"; N_UDP="$(full "$(sed 's/^-$//; s/,/ /g' <<<"$OLD_UDP_PORTS")")"
    N_PORT="$OLD_NODE_PORT"; N_PANEL="$OLD_PANEL"
    N_API="$(awk '/deny all/{print $4}' "$CONF" | head -n1)"
    N_PANEL_IP="$(sed -n 's/.* allow \([0-9.]*\); deny all.*/\1/p' "$CONF" | head -n1)"
    if [[ -n "$N_API" && -n "$N_PANEL_IP" ]]; then
        save "$NODES/node1"; mv "$DIR/answers" "$DIR/answers.old"
        ok "Настройка прошлой версии сохранена как нода «node1»."
    fi
fi

show() { # show <имя> — порты для панели и связь
    local m mark; load "$1"
    echo -e "\n${BOLD}● $1${RESET}  [$N_IP6]"
    echo "    Node Port в панели: $N_API"
    for m in "$N_API:$N_PORT" $N_TCP; do
        if tcp_ok "$N_IP6" "${m##*:}"; then mark="${GREEN}✔ отвечает${RESET}"; else mark="${RED}✘ не отвечает${RESET}"; fi
        echo -e "    TCP ${m%%:*} → порт ноды ${m##*:}  $mark"
    done
    for m in $N_UDP; do echo "    UDP ${m%%:*} → порт ноды ${m##*:}  (UDP так не проверить)"; done
}

build() { # собрать nginx.conf из всех нод и проверить; при ошибке вернуть прежний
    local n m body=""
    for n in $(names); do
        load "$n"; body+="    # $n"$'\n'
        for m in $N_TCP; do body+="    server { listen ${m%%:*} so_keepalive=on; proxy_pass [$N_IP6]:${m##*:}; proxy_timeout 1h; tcp_nodelay on; }"$'\n'; done
        for m in $N_UDP; do body+="    server { listen ${m%%:*} udp reuseport; proxy_pass [$N_IP6]:${m##*:}; proxy_timeout 3m; }"$'\n'; done
        body+="    server { listen $N_API so_keepalive=on; proxy_pass [$N_IP6]:$N_PORT; proxy_timeout 1h; tcp_nodelay on; allow $N_PANEL_IP; deny all; }"$'\n'
    done
    if [[ -f "$CONF" ]]; then cp "$CONF" "$CONF.bak"; fi
    cat > "$CONF" <<NGX
# Создан ru_relay.sh — не править вручную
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
${body}}
NGX
    if ! nginx -t -c "$CONF" >/tmp/vpn-relay-test 2>&1; then
        cat /tmp/vpn-relay-test
        if [[ -f "$CONF.bak" ]]; then cp "$CONF.bak" "$CONF"; fi
        return 1
    fi
}
apply() { # reload не рвёт соединения других нод
    if systemctl is-active --quiet vpn-relay; then systemctl reload vpn-relay; else systemctl restart vpn-relay; fi
    sleep 2
    systemctl is-active --quiet vpn-relay || die "Посредник не запустился." "journalctl -u vpn-relay --no-pager | tail -20"
}
ufw_on() { command -v ufw >/dev/null && grep -q 'Status: active' <<<"$(ufw status 2>/dev/null || true)"; }
ufw_node() { # ufw_node allow|delete — правила загруженной ноды
    local m d=(); if [[ $1 == delete ]]; then d=(delete); fi
    ufw_on || return 0
    for m in $N_TCP; do ufw "${d[@]}" allow "${m%%:*}/tcp" >/dev/null || true; done
    for m in $N_UDP; do ufw "${d[@]}" allow "${m%%:*}/udp" >/dev/null || true; done
    ufw "${d[@]}" allow from "$N_PANEL_IP" to any port "$N_API" proto tcp >/dev/null || true
}

if [[ $CMD == list ]]; then
    if [[ -z "$(names)" ]]; then echo "Нод пока нет. Добавить: bash ru_relay.sh"; fi
    for n in $(names); do show "$n"; done
    exit 0
fi
if [[ $CMD == del ]]; then
    DEL="${2:-}"
    [[ "$DEL" =~ ^[a-z0-9_-]+$ && -f "/etc/vpn-relay/nodes/$DEL" ]] || die "Нет такой ноды: $DEL" "Имена: $(names | tr '\n' ' ')"
    load "$DEL"; ufw_node delete
    # Файл не стираем, а откладываем: настройку можно вернуть
    mkdir -p /etc/vpn-relay/deleted; mv "/etc/vpn-relay/nodes/$DEL" "/etc/vpn-relay/deleted/$DEL"
    if [[ -n "$(names)" ]]; then build || die "Конфиг не прошёл проверку."; apply
    else systemctl disable --now vpn-relay >/dev/null 2>&1 || true; fi
    ok "Нода «$DEL» удалена из посредника."
    exit 0
fi

# ── Вопросы ──────────────────────────────────────────────────
if [[ -n "$(names)" ]]; then
    echo -e "${BOLD}Уже настроены:${RESET}"
    for n in $(names); do load "$n"; echo "  $n  [$N_IP6]"; done
    echo "Новое имя — добавить ноду, имя из списка — изменить её."
fi
ask NODE_NAME "Имя ноды латиницей, например sweden" ""
NODE_NAME="${NODE_NAME,,}"
[[ "$NODE_NAME" =~ ^[a-z0-9_-]{1,32}$ ]] || die "Недопустимое имя: $NODE_NAME" "Только латиница, цифры, - и _"
D_IP6=""; D_TCP="443 444 6437"; D_UDP="8443"; D_PORT="2222"; D_API=""; D_PANEL=""
for n in $(names); do load "$n"; D_PANEL="$N_PANEL"; done
if [[ -f "$NODES/$NODE_NAME" ]]; then
    load "$NODE_NAME"; D_IP6="$N_IP6"; D_TCP="$N_TCP"; D_UDP="${N_UDP:--}"; D_PORT="$N_PORT"; D_API="$N_API"; D_PANEL="$N_PANEL"
fi
ask NODE_IP6  "IPv6 этой ноды" "$D_IP6"
ask TCP_PORTS "TCP-порты VLESS на ноде через пробел" "$D_TCP"
ask UDP_PORTS "UDP-порты Hysteria2 на ноде («-» — не нужны)" "$D_UDP"
ask NODE_PORT "Node Port на ноде" "$D_PORT"
ask PANEL     "Домен или IPv4 панели" "$D_PANEL"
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
declare -A SEEN=()   # порты других нод и уже выбранные: "tcp443" → имя
for n in $(names); do
    if [[ "$n" == "$NODE_NAME" ]]; then continue; fi
    load "$n"
    for m in $N_TCP "$N_API"; do SEEN[tcp${m%%:*}]="$n"; done
    for m in $N_UDP; do SEEN[udp${m%%:*}]="$n"; done
done
busy() { [[ -n "${SEEN[$1$2]:-}" || -n "$(port_owner "$1" "$2")" ]]; }
pick() { # pick tcp|udp <порт на ноде> [внешний] → PICKED
    local e="${3:-}" step=0 base=$2 own
    valid_port "$2" || die "Некорректный порт: $2"
    if [[ -n "$e" ]]; then
        valid_port "$e" || die "Некорректный порт: $e"
        own="${SEEN[$1$e]:-$(port_owner "$1" "$e")}"
        if [[ -n "$own" ]]; then die "Внешний порт $e/$1 уже занят: $own." "Укажи другой или просто «$2» — свободный выберется сам."; fi
    else
        # Свободен такой же — берём его, иначе 443 → 8443, 9443, 10443...; 2222 → 3222, 4222...
        e=$2
        if (( base < 1024 )); then base=$((base + 7000)); fi
        while busy "$1" "$e"; do
            step=$((step + 1)); e=$((base + step * 1000))
            if (( e > 65535 )); then e=$((20000 + RANDOM % 12000)); fi
            if (( step > 500 )); then die "Не нашёл свободный порт для $2/$1."; fi
        done
    fi
    SEEN[$1$e]="$NODE_NAME"; PICKED=$e
}
ext() { if [[ "$1" == *:* ]]; then echo "${1%%:*}"; fi; }
TCP_NEW=""; UDP_NEW=""
for p in ${TCP_PORTS//,/ }; do pick tcp "${p##*:}" "$(ext "$p")"; TCP_NEW+="$PICKED:${p##*:} "; done
for p in ${UDP_PORTS//,/ }; do pick udp "${p##*:}" "$(ext "$p")"; UDP_NEW+="$PICKED:${p##*:} "; done
pick tcp "$NODE_PORT" "${API_LISTEN:-$D_API}"; API_NEW=$PICKED

echo -e "\n${BOLD}Нода «$NODE_NAME» [$NODE_IP6]:${RESET}"
for m in $TCP_NEW; do echo "  TCP ${m%%:*} → ${m##*:}"; done
for m in $UDP_NEW; do echo "  UDP ${m%%:*} → ${m##*:}"; done
echo "  TCP $API_NEW → $NODE_PORT (только для панели $PANEL_IP)"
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

PREV=""
if [[ -f "$NODES/$NODE_NAME" ]]; then PREV="$(cat "$NODES/$NODE_NAME")"; load "$NODE_NAME"; ufw_node delete; fi
N_IP6="$NODE_IP6"; N_TCP="${TCP_NEW% }"; N_UDP="${UDP_NEW% }"; N_PORT="$NODE_PORT"; N_API="$API_NEW"; N_PANEL="$PANEL"; N_PANEL_IP="$PANEL_IP"
save "$NODES/$NODE_NAME"
if ! build; then
    if [[ -n "$PREV" ]]; then printf '%s\n' "$PREV" > "$NODES/$NODE_NAME"; load "$NODE_NAME"; ufw_node allow
    else mkdir -p /etc/vpn-relay/deleted; mv "$NODES/$NODE_NAME" /etc/vpn-relay/deleted/; fi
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
load "$NODE_NAME"; ufw_node allow

systemctl daemon-reload
systemctl enable vpn-relay >/dev/null 2>&1
apply
for m in $N_TCP "$N_API"; do
    [[ -n "$(ss -Hltn "( sport = :${m%%:*} )")" ]] || die "Порт ${m%%:*} не открылся." "tail -20 /var/log/vpn-relay.log"
done
ok "Посредник работает (служба vpn-relay, стартует сам после перезагрузки)."
show "$NODE_NAME"
echo "    (✘ до установки ноды — нормально, проверить позже: команда list)"

cat <<TXT

══════ ЧТО ДАЛЬШЕ ══════
1. DNS: создай ОТДЕЛЬНЫЙ домен для этой ноды, только A-запись (без AAAA, DNS only):
     например ru-$NODE_NAME.твой-домен → ${MY_IP4:-IPv4 этого сервера}
   Он нужен, потому что панель не разрешает двум нодам одинаковый адрес.
2. На зарубежном сервере: node_setup.sh, IPv6 посредника: $MY_IP6
3. Панель → Nodes: Address = этот домен, Node Port = $N_API
4. Панель → Hosts: Address = этот домен, SNI = домен самой ноды, порты:
TXT
for m in $N_TCP; do echo "     inbound ${m##*:} → порт хоста ${m%%:*}"; done
for m in $N_UDP; do echo "     inbound ${m##*:} (Hysteria2) → порт хоста ${m%%:*}"; done

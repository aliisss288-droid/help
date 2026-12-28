#!/usr/bin/env bash
# ============================================================
#  node_setup.sh — полная автонастройка ноды Remnawave одной командой
#
#  Ввёл данные в начале → подтвердил → дальше всё делается само:
#   1. обновление системы, Docker + compose
#   2. sudo-пользователь с SSH-ключом
#   3. BBR, UFW (только нужные порты), блокировка ICMP
#   4. Hysteria2: сертификат Let's Encrypt (certbot) + автопродление (cron, 28-е число)
#   5. remnanode: /opt/remnanode/docker-compose.yml заполняется и запускается сам
#   6. Selfsteal: Caddy со своим сертификатом (/opt/caddy) и сайтом-заглушкой —
#      случайный шаблон из DigneZzZ/remnawave-scripts (MIT), уникальный для каждой установки
#      (выбрать вручную: SELFSTEAL_TEMPLATE=filecloud|speedtest|YouTube|10gag|...)
#   7. Config Profile для панели: /opt/remnanode/profile.json
#   8. SSH на новый порт (старый закрывается только после проверки входа)
#      + fail2ban: блокирует тех, кто подбирает вход по SSH
#   9. по желанию: SOCKS5-прокси для панели (этот сервер — посредник для другой ноды)
#  10. итоговая проверка всего, при ошибке — подсказка, как исправить
#
#  Запуск:
#   sudo bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/aliisss288-droid/help/main/node_setup.sh)'
#
#  Сервер только с IPv6 (без IPv4) поддерживается: адрес определяется сам.
#   IPv4, IPv6 или оба сразу — вопросы те же. На сервере без IPv4 сайты без IPv6 идут через Cloudflare WARP.
#   КАСКАД (клиент → RU-нода → эта нода): выбери протокол 6 «Мост». Скрипт выведет готовые куски для профиля RU-ноды.
#   Переменные: PROTOCOLS=bridge, NODE_TAG (SE01), RU_ADDR (IP RU-сервера), RU_API_PORT, BRIDGE_PORT,
#   IPV6_ONLY=y|n, USE_WARP=y|n
#
#  Повторный запуск безопасен: готовые шаги пропускаются или обновляются.
#  Любой вопрос можно пропустить, задав переменную окружения заранее:
#   NEW_USER, USER_PASS, SSH_PORT, SSH_PUBKEY, SECRET_KEY, NODE_PORT, PANEL_IP,
#   PROTOCOLS="tcp,xhttp,grpc,hy2" (или "all"), SELFSTEAL=y|n, SELFSTEAL_DOMAIN,
#   SELFSTEAL_PORT, REALITY_SNI, HY2_DOMAIN, HY2_PORT, CERT_EMAIL,
#   TCP_PORT, XHTTP_PORT, GRPC_PORT, SOCKS5=y|n, SOCKS_PORT, SOCKS_USER,
#   SOCKS_NODE_ADDR (адрес:порт ноды, до которой проверить связь), ASSUME_YES=1
# ============================================================
set -Eeuo pipefail

SCRIPT_URL="https://raw.githubusercontent.com/aliisss288-droid/help/main/node_setup.sh"
# Домен (или IP) панели по умолчанию: в вопросе про панель Enter подставит его.
# Поменяй здесь один раз, если панель переедет. Пусто — спрашивать каждый раз.
PANEL_DEFAULT=""
ANSWERS_FILE="/root/.node_setup_answers"   # ответы прошлого запуска на этом сервере
NODE_DIR="/opt/remnanode"
CERTBOT_DIR="/opt/certbot"
CADDY_DIR="/opt/caddy"
SUMMARY_FILE="/root/node-setup-summary.txt"
INSTALL_LOG=""

# ── Вывод ────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { echo -e "${CYAN}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
head_()   { echo -e "\n${BOLD}══════ $* ══════${RESET}"; }

# fail <что случилось> [как исправить] — понятная ошибка с готовым решением
fail() {
    echo -e "\n${RED}[ОШИБКА]${RESET}  $1" >&2
    if [[ -n "${2:-}" ]]; then echo -e "${YELLOW}[РЕШЕНИЕ]${RESET} $2" >&2; fi
    if [[ -n "$INSTALL_LOG" ]]; then echo -e "          Подробный лог: tail -50 $INSTALL_LOG" >&2; fi
    echo -e "          После исправления запусти скрипт ещё раз — готовые шаги он пропустит." >&2
    exit 1
}
die() { fail "$@"; }

# Любой неожиданный сбой: показать команду и строку, а не выйти молча
on_error() {
    local rc=$? line=$1 cmd=$2
    [[ "$BASHPID" == "$$" ]] || return 0
    echo -e "\n${RED}[ОШИБКА]${RESET}  Неожиданный сбой (код $rc) в строке $line:" >&2
    echo -e "          $cmd" >&2
    echo -e "${YELLOW}[РЕШЕНИЕ]${RESET} Смотри вывод выше${INSTALL_LOG:+ и лог: tail -50 $INSTALL_LOG}." >&2
    echo -e "          Запусти скрипт ещё раз — готовые шаги он пропустит. Если повторится — пришли этот вывод." >&2
}
trap 'on_error $LINENO "$BASH_COMMAND"' ERR

# ── Предварительные проверки ─────────────────────────────────
[[ $EUID -eq 0 ]] || die "Скрипт запущен не от root." \
    "Запусти так: sudo bash -c 'bash <(curl -fsSL $SCRIPT_URL)'"
command -v apt-get >/dev/null || die "Поддерживаются только Ubuntu и Debian." \
    "Переустанови сервер на Ubuntu 24.04 или 22.04."
command -v systemctl >/dev/null || die "На сервере нет systemd." \
    "Нужен обычный KVM-VPS с Ubuntu 24.04 или 22.04."

# ============================================================
#  Помощники ввода (читаем из /dev/tty — работает и через curl | bash)
# ============================================================
tty_read() { # tty_read <var> <prompt> [-s]
    local __v
    if [[ "${3:-}" == "-s" ]]; then read -rsp "$2" __v </dev/tty; echo >&2
    else read -rp "$2" __v </dev/tty; fi
    printf -v "$1" '%s' "$__v"
}

# ask <var> <prompt> [default] — пропускается, если переменная уже задана
ask() {
    local __var=$1 __prompt=$2 __def=${3:-} __val
    if [[ -n "${!__var:-}" ]]; then return 0; fi
    while true; do
        if [[ -n "$__def" ]]; then
            tty_read __val "$__prompt [$__def]: "
            __val=${__val:-$__def}
        else
            tty_read __val "$__prompt: "
        fi
        if [[ -n "$__val" ]]; then break; fi
        warn "Значение не может быть пустым."
    done
    printf -v "$__var" '%s' "$__val"
}

ask_yn() { # ask_yn <var> <prompt> <default y|n>
    local __var=$1 __ans
    if [[ -z "${!__var:-}" ]]; then
        tty_read __ans "$2 [$( [[ $3 == y ]] && echo 'Y/n' || echo 'y/N')]: "
        __ans=${__ans:-$3}
    else
        __ans=${!__var}
    fi
    if [[ "${__ans,,}" =~ ^(y|yes|д|да|1)$ ]]; then printf -v "$__var" 'y'; else printf -v "$__var" 'n'; fi
}

valid_port()   { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 )); }
valid_ip()     { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/([0-9]|[12][0-9]|3[0-2]))?$ ]]; }
valid_ip6()    { [[ "$1" =~ ^[0-9a-fA-F:]+$ && "$1" == *:*:* ]] && [[ -n "$(getent ahostsv6 "$1" 2>/dev/null || true)" ]]; }
is_private_ip4() { [[ "$1" =~ ^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]; }
valid_email()  { [[ "$1" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; }
valid_domain() { [[ "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$ ]]; }

ask_domain() { # ask_domain <var> <prompt> — убирает https:// и /путь, проверяет формат
    local __var=$1 __d
    while true; do
        ask "$__var" "$2"
        __d="${!__var,,}"; __d="${__d#http://}"; __d="${__d#https://}"; __d="${__d%%/*}"
        printf -v "$__var" '%s' "$__d"
        if valid_domain "$__d"; then return 0; fi
        warn "Некорректный домен: $__d"; printf -v "$__var" '%s' ""
    done
}

# Занятые TCP-порты — чтобы протоколы не конфликтовали между собой
declare -A USED_TCP=()
ask_tcp_port() { # ask_tcp_port <var> <prompt> <default> <label>
    local __var=$1 __p
    while true; do
        ask "$__var" "$2" "$3"
        __p=${!__var}
        if ! valid_port "$__p"; then
            warn "Некорректный порт: $__p"
        elif [[ -n "${USED_TCP[$__p]:-}" ]]; then
            warn "TCP-порт $__p уже занят: ${USED_TCP[$__p]}"
        else
            USED_TCP[$__p]=$4; return 0
        fi
        printf -v "$__var" '%s' ""
    done
}

pubkey_ok() { # проверка публичного ключа через ssh-keygen (или по формату, если его нет)
    local f rc=1
    if command -v ssh-keygen >/dev/null; then
        f="$(mktemp)"; printf '%s\n' "$1" > "$f"
        if ssh-keygen -l -f "$f" >/dev/null 2>&1; then rc=0; fi
        rm -f "$f"; return $rc
    fi
    [[ "$1" =~ ^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)|sk-[a-z0-9-]+@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+ ]]
}

get_server_ip() {
    local u addr
    for u in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
        addr="$(curl -4 -fsS --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]' || true)"
        if [[ "$addr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then echo "$addr"; return 0; fi
    done
    ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1 || true
}

get_server_ip6() {
    local u addr
    for u in https://api6.ipify.org https://ipv6.icanhazip.com; do
        addr="$(curl -6 -fsS --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]' || true)"
        if [[ "$addr" == *:*:* ]]; then echo "$addr"; return 0; fi
    done
    ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1 || true
}

check_dns6() { # check_dns6 <domain> — на сервере без IPv4 нужна AAAA-запись, а A-записи быть не должно
    local domain=$1 aaaa a go=""
    aaaa="$(getent ahostsv6 "$domain" 2>/dev/null | awk '$1 !~ /^::ffff:/ {print $1}' | sort -u || true)"
    a="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | head -n1 || true)"
    if grep -qxF "$SERVER_IP6" <<<"$aaaa"; then
        success "DNS: $domain → $SERVER_IP6 (AAAA, совпадает)"
        if [[ -n "$a" ]]; then warn "У $domain есть ещё A-запись ($a). Удали её: сертификат выпускается по IPv6."; fi
        return 0
    fi
    warn "AAAA-запись $domain → ${aaaa:-нет}, а IPv6 сервера → $SERVER_IP6 (НЕ совпадает). Сертификат не выпустится."
    ask_yn go "Продолжить всё равно?" n
    [[ $go == y ]] || die "Остановлено: DNS для $domain не указывает на сервер." \
        "В DNS-панели домена создай AAAA-запись $domain → $SERVER_IP6 (DNS only, без прокси Cloudflare), подожди 5–10 минут."
}

check_dns() { # check_dns <domain>
    local domain=$1 resolved go=""
    if [[ $IPV6_ONLY == y ]]; then check_dns6 "$domain"; return 0; fi
    if [[ -z "$SERVER_IP" ]]; then warn "IP сервера неизвестен — пропускаю проверку DNS для $domain."; return 0; fi
    resolved="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | head -n1 || true)"
    if [[ "$resolved" == "$SERVER_IP" ]]; then
        success "DNS: $domain → $resolved (совпадает)"
        return 0
    fi
    if [[ -z "$resolved" ]]; then
        warn "Домен $domain не резолвится — нет A-записи."
    else
        warn "A-запись $domain → $resolved, а IP сервера → $SERVER_IP (НЕ совпадает)."
    fi
    warn "Без правильной A-записи сертификат НЕ выпустится. Нужна A-запись: $domain → $SERVER_IP"
    ask_yn go "Продолжить всё равно?" n
    [[ $go == y ]] || die "Остановлено: DNS для $domain не указывает на сервер." \
        "В DNS-панели домена создай A-запись $domain → $SERVER_IP (без прокси Cloudflare), подожди 5–10 минут."
}

# ── IP / домен панели ────────────────────────────────────────
ip2int() { # ip2int <ip> <переменная> — IPv4 в число (без подоболочек)
    local a b c d
    IFS=. read -r a b c d <<<"$1"
    printf -v "$2" '%d' $(( (10#$a << 24) + (10#$b << 16) + (10#$c << 8) + 10#$d ))
}
in_cidr() { # in_cidr <ip> <сеть/длина>
    local net=${2%/*} len=${2#*/} mask ipn netn
    mask=$(( len == 0 ? 0 : (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
    ip2int "$1" ipn
    ip2int "$net" netn
    (( (ipn & mask) == (netn & mask) ))
}
# Диапазоны прокси Cloudflare: за ними не настоящий IP сервера панели
CF_NETS="173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 108.162.192.0/18
190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13 104.24.0.0/14
172.64.0.0/13 131.0.72.0/22"
is_cloudflare_ip() {
    local n
    for n in $CF_NETS; do if in_cidr "$1" "$n"; then return 0; fi; done
    return 1
}

# PANEL_IP: пусто / IP / домен (можно с https:// и портом) → IP; домен сохраняется в PANEL_HOST
normalize_panel() {
    local v="${PANEL_IP,,}" r
    PANEL_IP6=""
    v="${v//[[:space:]]/}"; v="${v#http://}"; v="${v#https://}"; v="${v%%/*}"
    if valid_ip6 "$v"; then PANEL_IP=""; PANEL_IP6="$v"; PANEL_HOST=""; return 0; fi
    v="${v%%:*}"
    PANEL_IP="$v"; PANEL_HOST=""
    if [[ -z "$v" ]] || valid_ip "$v"; then return 0; fi
    if ! valid_domain "$v"; then warn "Это не IP и не домен: $v"; return 1; fi
    r="$(getent ahostsv4 "$v" 2>/dev/null | awk '{print $1}' | head -n1 || true)"
    PANEL_IP6="$(getent ahostsv6 "$v" 2>/dev/null | awk '$1 !~ /^::ffff:/ {print $1}' | head -n1 || true)"
    if [[ -z "$r" && -n "$PANEL_IP6" ]]; then
        PANEL_HOST="$v"; PANEL_IP=""; success "Панель: $v → $PANEL_IP6"; return 0
    fi
    if [[ -z "$r" ]]; then warn "Домен $v не резолвится — проверь написание или укажи IP."; return 1; fi
    if is_cloudflare_ip "$r"; then
        warn "Домен $v идёт через прокси Cloudflare ($r) — это не настоящий IP панели, нода будет недоступна."
        warn "Укажи IP сервера панели или домен без прокси (серое облако в Cloudflare)."
        PANEL_IP=""; PANEL_IP6=""; return 1
    fi
    PANEL_HOST="$v"; PANEL_IP="$r"
    success "Панель: $v → $r"
}

# Какие процессы слушают порт: port_owners tcp|udp <port> → "имя:pid имя:pid ..."
port_owners() {
    local flag=t; [[ $1 == udp ]] && flag=u
    { ss -Hlnp$flag "( sport = :$2 )" 2>/dev/null | grep -o '"[^"]*",pid=[0-9]*' \
        | sed 's/^"\([^"]*\)",pid=\([0-9]*\)$/\1:\2/' | sort -u | tr '\n' ' '; } || true
}

# Процесс работает внутри наших контейнеров (remnanode / selfsteal-caddy / certbot)?
is_our_container_process() { # is_our_container_process <pid>
    local pid=$1 id ids
    [[ -r "/proc/$pid/cgroup" ]] || return 1
    command -v docker >/dev/null || return 1
    ids="$(docker ps -q --no-trunc --filter name=remnanode --filter name=selfsteal-caddy --filter name=certbot --filter name=socks5-proxy 2>/dev/null || true)"
    for id in $ids; do
        if grep -q "$id" "/proc/$pid/cgroup"; then return 0; fi
    done
    return 1
}

# Чужие процессы на порту (не наши контейнеры и не sshd): foreign_port_owners tcp|udp <port>
foreign_port_owners() {
    local entry name pid out=""
    for entry in $(port_owners "$1" "$2"); do
        name=${entry%%:*}; pid=${entry##*:}
        if is_our_container_process "$pid"; then continue; fi
        case "$name" in
            rw-node|rw-core|xray|caddy|node|docker-proxy|sshd|systemd|certbot|gost) continue ;;
        esac
        out+="$entry "
    done
    echo "$out"
}

# Остановить чужую службу, занявшую порт (на сервере должна работать только эта установка)
free_port_owner() { # free_port_owner <имя> <pid> <порт/назначение>
    local unit
    unit="$(ps -o unit= -p "$2" 2>/dev/null | tr -d '[:space:]' || true)"
    case "$unit" in
        ""|-|ssh.service|sshd.service|ssh.socket|systemd-*|init.scope|session-*.scope|user@*.service)
            die "Порт $3 занят программой «$1» (pid $2), и её нельзя остановить автоматически." \
                "Останови её вручную: kill $2  и запусти скрипт снова." ;;
    esac
    warn "Порт $3 занят службой $unit («$1») — останавливаю её и отключаю автозапуск."
    systemctl disable --now "$unit" >/dev/null 2>&1 || systemctl stop "$unit" >/dev/null 2>&1 || true
}

# Порт должен быть свободен или занят «нашими» процессами; чужие службы останавливаются сами
check_port_free() { # check_port_free tcp|udp <port> <назначение>
    local foreign entry
    foreign="$(foreign_port_owners "$1" "$2")"
    if [[ -z "$foreign" ]]; then return 0; fi
    for entry in $foreign; do
        free_port_owner "${entry%%:*}" "${entry##*:}" "$2/$1 ($3)"
    done
    sleep 2
    foreign="$(foreign_port_owners "$1" "$2")"
    if [[ -n "$foreign" ]]; then
        die "Порт $2/$1 ($3) всё ещё занят: $foreign" "Останови вручную: kill <pid> (pid указан выше) и запусти скрипт снова."
    fi
    success "Порт $2/$1 освобождён."
}

# wait_until <секунд> <команда...> — ждать, пока команда не станет успешной
wait_until() {
    local t=$1 i; shift
    for ((i = 0; i < t; i += 3)); do
        if "$@" >/dev/null 2>&1; then return 0; fi
        sleep 3
    done
    return 1
}

# ВАЖНО: при set -o pipefail конструкция «cmd | grep -q» может ложно вернуть ошибку
# (grep закрывает канал раньше, cmd получает SIGPIPE). Поэтому вывод сначала сохраняем.
tcp_listen()  { [[ -n "$(ss -Hltn "( sport = :$1 )" 2>/dev/null)" ]]; }
unit_loaded() { [[ "$(systemctl show -p LoadState --value "$1" 2>/dev/null)" == loaded ]]; }
cron_has()    { grep -qF "$1" <<<"$(crontab -l 2>/dev/null || true)"; }
ufw_active()  { grep -q 'Status: active' <<<"$(ufw status 2>/dev/null || true)"; }

# retry <попыток> <команда...> — для сетевых операций
retry() {
    local n=$1 i; shift
    for ((i = 1; i <= n; i++)); do
        if "$@"; then return 0; fi
        if (( i < n )); then echo "[retry] попытка $i/$n не удалась, повтор через 10 с..."; sleep 10; fi
    done
    return 1
}

# ── Защита: не запускать на сервере панели и не останавливать чужое без спроса ──
# Ниже скрипт останавливает все Docker-контейнеры, поэтому проверяем до любых изменений.
guard_containers() {
    local list names go=""
    command -v docker >/dev/null || return 0
    list="$(docker ps -a --format '{{.Names}} {{.Image}}' 2>/dev/null || true)"
    if grep -qE '^remnawave(-db|-redis|-subscription-page)? |(^| |/)remnawave/backend([:@]|$)' <<<"$list"; then
        die "Это сервер ПАНЕЛИ Remnawave — node_setup.sh здесь запускать нельзя, он остановил бы панель." \
            "Ничего не изменено. Запусти скрипт на сервере ноды."
    fi
    names="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -vxE 'remnanode|selfsteal-caddy|certbot|socks5-proxy' | tr '\n' ' ' || true)"
    if [[ -n "${names// /}" && "${ASSUME_YES:-}" != 1 ]]; then
        warn "На сервере работают другие контейнеры: $names"
        warn "Скрипт их остановит и отключит автозапуск (данные не удаляются)."
        ask_yn go "Продолжить?" n
        [[ $go == y ]] || die "Остановлено, ничего не изменено." "Запусти скрипт на сервере без других контейнеров."
    fi
}
guard_containers

SERVER_IP="$(get_server_ip)"
# Адрес из внутренней сети хостера снаружи недоступен — это не IPv4 сервера
if [[ -n "$SERVER_IP" ]] && is_private_ip4 "$SERVER_IP"; then SERVER_IP=""; fi
SERVER_IP6="$(get_server_ip6)"
if [[ -z "${IPV6_ONLY:-}" ]]; then
    IPV6_ONLY=n
    if [[ -z "$SERVER_IP" && -n "$SERVER_IP6" ]]; then IPV6_ONLY=y; fi
fi
REC=A; SERVER_ADDR="${SERVER_IP:-$SERVER_IP6}"
if [[ $IPV6_ONLY == y ]]; then
    [[ -n "$SERVER_IP6" ]] || die "Включён режим IPV6_ONLY, но IPv6-адрес сервера не найден." "Проверь: ip -6 addr ; curl -6 https://api6.ipify.org"
    REC=AAAA; SERVER_ADDR="$SERVER_IP6"
    info "На сервере нет IPv4 — режим «только IPv6» ($SERVER_IP6)."
fi

# Текущие порты SSH (через них ты сейчас подключён — их не трогаем до проверки входа)
mkdir -p /run/sshd
CURRENT_SSH_PORTS="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -u | tr '\n' ' ' || true)"
CURRENT_SSH_PORTS="${CURRENT_SSH_PORTS:-22}"

# ============================================================
#  1. СБОР ПАРАМЕТРОВ
# ============================================================
# Повторный запуск на этом же сервере: можно взять все прошлые ответы и ничего не вводить заново
REUSE=n
if [[ -f "$ANSWERS_FILE" ]]; then
    head_ "Ответы прошлого запуска"
    info "На этом сервере сохранены ответы прошлой установки ($ANSWERS_FILE)."
    REUSE=""   # пусто — чтобы ask_yn действительно задал вопрос
    ask_yn REUSE "Использовать их? (n — ввести всё заново)" y
    if [[ $REUSE == y ]]; then
        # Переменные окружения, заданные при запуске, важнее сохранённых
        while IFS= read -r line; do
            [[ "$line" =~ ^[A-Z_][A-Z0-9_]*= ]] || continue
            name="${line%%=*}"
            if [[ -z "${!name+x}" ]]; then eval "$line"; fi
        done < "$ANSWERS_FILE"
        success "Ответы загружены — останется только проверить итог и подтвердить."
    fi
fi

head_ "Пользователь и SSH"

while true; do
    ask NEW_USER "Имя нового пользователя"
    if [[ "$NEW_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ && "$NEW_USER" != root ]]; then break; fi
    warn "Недопустимое имя (латиница в нижнем регистре, цифры, _ и -)."; NEW_USER=""
done

_pass2=""
# При повторном запуске с прошлыми ответами пароль существующего пользователя не трогаем
SKIP_PASS=n
if [[ $REUSE == y ]] && id "$NEW_USER" &>/dev/null; then SKIP_PASS=y; fi
if [[ $SKIP_PASS == n && -z "${USER_PASS:-}" ]]; then
    while true; do
        if id "$NEW_USER" &>/dev/null; then
            tty_read USER_PASS "Пароль для '$NEW_USER' (для sudo; Enter — оставить текущий): " -s
            if [[ -z "$USER_PASS" ]]; then break; fi
        else
            tty_read USER_PASS "Пароль для '$NEW_USER' (нужен для sudo): " -s
            if [[ -z "$USER_PASS" ]]; then warn "Пароль не может быть пустым."; continue; fi
        fi
        tty_read _pass2 "Повтори пароль: " -s
        if [[ "$USER_PASS" == "$_pass2" ]]; then break; fi
        warn "Пароли не совпадают."; USER_PASS=""
    done
fi

ask_tcp_port SSH_PORT "Порт SSH" "8833" "SSH"

while true; do
    ask SSH_PUBKEY "Публичный SSH-ключ (ssh-ed25519 AAAA... или ssh-rsa AAAA...)"
    SSH_PUBKEY="$(printf '%s' "$SSH_PUBKEY" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    if pubkey_ok "$SSH_PUBKEY"; then break; fi
    warn "Это не публичный ключ OpenSSH. В PuTTYgen копируй поле «Public key for pasting into OpenSSH authorized_keys»."
    SSH_PUBKEY=""
done

head_ "Нода Remnawave"

while true; do
    ask SECRET_KEY "SECRET_KEY ноды (панель: Nodes → Management → Copy docker-compose.yml)"
    # Чистим, если вставили целиком строку вида SECRET_KEY="...." или - SECRET_KEY=...
    SECRET_KEY="${SECRET_KEY#*SECRET_KEY=}"; SECRET_KEY="${SECRET_KEY#*SECRET_KEY: }"
    SECRET_KEY="${SECRET_KEY//\"/}"; SECRET_KEY="${SECRET_KEY//\'/}"
    SECRET_KEY="$(printf '%s' "$SECRET_KEY" | tr -d '[:space:]')"
    if [[ "$SECRET_KEY" =~ ^[A-Za-z0-9+/=_-]{100,}$ ]]; then break; fi
    warn "SECRET_KEY выглядит неправильно (должна быть длинная строка вида eyJub2RlQ2Vy...). Скопируй заново из панели."
    SECRET_KEY=""
done

# Метки inbound'ов в панели не могут повторяться у разных нод — поэтому у каждой ноды своё имя
while true; do
    ask NODE_TAG "Короткое имя ноды для панели, у каждой своё (например SE01)"
    NODE_TAG="${NODE_TAG^^}"
    if [[ "$NODE_TAG" =~ ^[A-Z0-9_]{2,12}$ ]]; then break; fi
    warn "Только латиница, цифры и _, от 2 до 12 символов."; NODE_TAG=""
done

ask_tcp_port NODE_PORT "Node Port (порт API ноды, как в панели)" "2222" "Node API"

# Панель: можно IP или домен. UFW понимает только IP, поэтому домен переводим в IP.
# Спрашивается ОДИН раз и используется везде: Node Port и SOCKS5 открываются только для неё.
PANEL_HOST=""
if [[ -z "${PANEL_IP+x}" ]]; then
    while true; do
        if [[ -n "$PANEL_DEFAULT" ]]; then
            tty_read PANEL_IP "Домен или IP панели [$PANEL_DEFAULT] (Enter — он, «-» — открыть для всех): "
            if [[ -z "$PANEL_IP" ]]; then PANEL_IP="$PANEL_DEFAULT"; elif [[ "$PANEL_IP" == "-" ]]; then PANEL_IP=""; fi
        else
            tty_read PANEL_IP "Домен или IP панели — открыть Node Port только для неё (Enter — для всех): "
        fi
        PANEL_INPUT="$PANEL_IP"
        if normalize_panel; then break; fi
    done
else
    PANEL_INPUT="$PANEL_IP"
    normalize_panel || die "PANEL_IP=$PANEL_IP — не удалось определить IP панели." \
        "Укажи IP вида 1.2.3.4, домен панели без прокси Cloudflare или оставь пустым."
fi

head_ "Протоколы"

USE_TCP=n; USE_XHTTP=n; USE_GRPC=n; USE_HY2=n; USE_BRIDGE=n
if [[ -z "${PROTOCOLS:-}" ]]; then
    echo "  1) VLESS TCP Reality   (443)"
    echo "  2) VLESS XHTTP Reality (444)"
    echo "  3) VLESS gRPC Reality  (6437)"
    echo "  4) Hysteria2           — UDP 8443"
    echo "  5) Все протоколы (1–4) — клиенты подключаются прямо к этой ноде"
    echo "  6) Мост для каскада    — клиент → RU-нода → эта нода (443)"
    tty_read PROTOCOLS "Какие включить? Номера через пробел или запятую [1]: "
    PROTOCOLS=${PROTOCOLS:-1}
fi
for p in ${PROTOCOLS//,/ }; do
    case "${p,,}" in
        1|tcp)            USE_TCP=y ;;
        2|xhttp)          USE_XHTTP=y ;;
        3|grpc)           USE_GRPC=y ;;
        4|hy2|hysteria2)  USE_HY2=y ;;
        5|all|все)        USE_TCP=y; USE_XHTTP=y; USE_GRPC=y; USE_HY2=y ;;
        6|bridge|мост)    USE_BRIDGE=y ;;
        *) die "Неизвестный протокол: $p" "Вводи номера 1–6 через пробел, например: 1 2 4" ;;
    esac
done

USE_REALITY=n
if [[ $USE_TCP == y || $USE_XHTTP == y || $USE_GRPC == y || $USE_BRIDGE == y ]]; then USE_REALITY=y; fi
BRIDGE_ONLY=n
if [[ $USE_BRIDGE == y && $USE_TCP$USE_XHTTP$USE_GRPC$USE_HY2 == nnnn ]]; then BRIDGE_ONLY=y; fi

if [[ $USE_TCP   == y ]]; then ask_tcp_port TCP_PORT   "Порт VLESS TCP Reality"  "443"  "proxy (TCP)"; fi
if [[ $USE_XHTTP == y ]]; then ask_tcp_port XHTTP_PORT "Порт VLESS XHTTP Reality"   "444"  "bg (XHTTP)"; fi
if [[ $USE_GRPC  == y ]]; then ask_tcp_port GRPC_PORT  "Порт VLESS gRPC Reality"  "6437" "bg-2 (gRPC)"; fi

if [[ $USE_HY2 == y ]]; then
    while true; do
        ask HY2_PORT "UDP-порт Hysteria2" "8443"
        if valid_port "$HY2_PORT"; then break; fi
        warn "Некорректный порт."; HY2_PORT=""
    done
    ask_domain HY2_DOMAIN "Домен для сертификата Hysteria2 (например secure-h2.de01.domain.com)"
fi

if [[ $USE_BRIDGE == y ]]; then
    ask_tcp_port BRIDGE_PORT "Порт моста" "$( [[ -z "${USED_TCP[443]:-}" ]] && echo 443 || echo 7443 )" "мост"
fi

# RU-сервер: через него идут клиенты (мост) и панель (если у этой ноды нет IPv4)
if [[ $USE_BRIDGE == y || $IPV6_ONLY == y ]]; then
    while [[ -z "${RU_ADDR+x}" ]]; do
        if [[ -n "$SERVER_IP6" ]]; then tty_read RU_ADDR "IPv6 RU-сервера (на нём: ip -6 addr; «-» — без RU-сервера): "
        else tty_read RU_ADDR "IPv4 RU-сервера («-» — без RU-сервера): "; fi
        RU_ADDR="${RU_ADDR//[[:space:]]/}"
        if [[ "$RU_ADDR" == - ]]; then RU_ADDR=""; break; fi
        if ! valid_ip6 "$RU_ADDR" && ! valid_ip "$RU_ADDR"; then warn "Это не IP-адрес: $RU_ADDR"; unset RU_ADDR; continue; fi
        if [[ "$RU_ADDR" != *:* && $IPV6_ONLY == y ]]; then warn "У этого сервера нет IPv4 — нужен именно IPv6 RU-сервера."; unset RU_ADDR; fi
    done
    if [[ -n "$RU_ADDR" ]]; then
        valid_ip6 "$RU_ADDR" || valid_ip "$RU_ADDR" || die "RU_ADDR=$RU_ADDR — это не IP-адрес."
        if [[ "$RU_ADDR" == "$SERVER_IP6" || "$RU_ADDR" == "$SERVER_IP" ]]; then
            die "$RU_ADDR — это адрес ЭТОГО сервера, а нужен адрес RU-сервера." "Посмотри на RU-сервере: ip -6 addr"
        fi
        while true; do
            ask RU_API_PORT "Порт на RU-сервере, через который панель видит эту ноду (у каждой ноды свой)" "2223"
            if valid_port "$RU_API_PORT"; then break; fi
            warn "Некорректный порт."; RU_API_PORT=""
        done
    elif [[ $IPV6_ONLY == y && -z "$PANEL_IP6" ]]; then
        warn "Ни RU-сервера, ни IPv6 у панели нет — панель НЕ сможет подключиться к этой ноде."
    fi
fi
RU_ADDR="${RU_ADDR:-}"
if [[ $IPV6_ONLY == y ]]; then
    # Выход в IPv4-интернет: без него через ноду откроются только сайты с IPv6
    ask_yn USE_WARP "Подключить Cloudflare WARP для сайтов без IPv6? (иначе они не откроются; «да» — согласие с условиями Cloudflare)" y
    SOCKS5="${SOCKS5:-n}"
fi
USE_WARP="${USE_WARP:-n}"
if [[ $BRIDGE_ONLY == y ]]; then
    # К мосту подключается только RU-нода: свой домен и сайт-заглушка не нужны
    SELFSTEAL="${SELFSTEAL:-n}"; SOCKS5="${SOCKS5:-n}"; REALITY_SNI="${REALITY_SNI:-www.microsoft.com}"
fi

head_ "Selfsteal"

SELFSTEAL=${SELFSTEAL:-}
if [[ $USE_REALITY == y ]]; then
    ask_yn SELFSTEAL "Нужен Selfsteal (сайт-заглушка для Reality)?" y
else
    ask_yn SELFSTEAL "Нужен Selfsteal (Reality не выбран — обычно не нужен)?" n
fi

if [[ $SELFSTEAL == y ]]; then
    ask_domain SELFSTEAL_DOMAIN "Домен Selfsteal (= serverNames в Reality, например secure-web.de01.domain.com)"
    if [[ $USE_HY2 == y && "$SELFSTEAL_DOMAIN" == "$HY2_DOMAIN" ]]; then
        die "Домены Selfsteal и Hysteria2 совпадают ($HY2_DOMAIN)." "Используй два разных поддомена, например secure-web.* и secure-h2.*"
    fi
    ask_tcp_port SELFSTEAL_PORT "Внутренний HTTPS-порт Selfsteal (= target Reality)" "9443" "Selfsteal"
    REALITY_SNI="$SELFSTEAL_DOMAIN"
    REALITY_TARGET="127.0.0.1:${SELFSTEAL_PORT}"
elif [[ $USE_REALITY == y ]]; then
    ask_domain REALITY_SNI "Чужой домен для маскировки Reality (SNI)"
    REALITY_TARGET="${REALITY_SNI}:443"
fi

# Порт 80 нужен для выпуска сертификатов (certbot / Caddy)
NEED_80=n
if [[ $USE_HY2 == y || $SELFSTEAL == y ]]; then NEED_80=y; fi
if [[ $NEED_80 == y && -n "${USED_TCP[80]:-}" ]]; then
    die "Порт 80 отдан под «${USED_TCP[80]}», а он нужен для выпуска сертификатов." "Выбери для «${USED_TCP[80]}» другой порт."
fi

if [[ $NEED_80 == y && -z "${CERT_EMAIL+x}" ]]; then
    while true; do
        tty_read CERT_EMAIL "E-mail для Let's Encrypt (Enter — без e-mail): "
        if [[ -z "$CERT_EMAIL" ]] || valid_email "$CERT_EMAIL"; then break; fi
        warn "Некорректный e-mail: $CERT_EMAIL"
    done
fi
CERT_EMAIL="${CERT_EMAIL:-}"
if [[ -n "$CERT_EMAIL" ]] && ! valid_email "$CERT_EMAIL"; then
    die "Некорректный e-mail: $CERT_EMAIL" "Укажи настоящий адрес или оставь пустым."
fi

# ── SOCKS5 для панели (этот сервер — посредник для другой ноды) ──
# Панель ──► socks5://логин:пароль@ЭТОТ_сервер:порт ──► другая нода (поле «Прокси URL» у той ноды)
SOCKS_DIR="/opt/socks5"
GOST_IMAGE="gogost/gost:3.3.0"
head_ "SOCKS5 для панели"
SOCKS5=${SOCKS5:-}
if [[ -f "$SOCKS_DIR/.env" ]]; then
    # Уже установлен — логин, пароль и порт не меняем, чтобы «Прокси URL» в панели остался рабочим
    # shellcheck disable=SC1091
    source "$SOCKS_DIR/.env"
    SOCKS5=y
    SOCKS_PORT="${SOCKS_PORT:-$OLD_SOCKS_PORT}"; SOCKS_USER="${SOCKS_USER:-$OLD_SOCKS_USER}"; SOCKS_PASS="${SOCKS_PASS:-$OLD_SOCKS_PASS}"
    if [[ -n "${USED_TCP[$SOCKS_PORT]:-}" ]]; then
        die "Порт SOCKS5 $SOCKS_PORT совпадает с портом «${USED_TCP[$SOCKS_PORT]}»." "Выбери для «${USED_TCP[$SOCKS_PORT]}» другой порт."
    fi
    USED_TCP[$SOCKS_PORT]="SOCKS5"
    info "SOCKS5 уже установлен (порт $SOCKS_PORT, логин $SOCKS_USER) — сохраню как есть."
else
    echo "Нужен, если панель не может достучаться до ДРУГОЙ ноды напрямую (IP той ноды недоступен"
    echo "из страны панели). Тогда у той ноды в панели в поле «Прокси URL» указывается SOCKS5 на"
    echo "этом сервере, и панель ходит к ней через него. Этот сервер должен быть доступен панели."
    ask_yn SOCKS5 "Поставить SOCKS5-прокси для панели на этом сервере?" n
    if [[ $SOCKS5 == y ]]; then
        # Порт, логин и пароль — автоматически (вводить нечего). Можно задать заранее: SOCKS_PORT, SOCKS_USER, SOCKS_PASS
        if [[ -z "${SOCKS_PORT:-}" ]]; then
            while true; do
                SOCKS_PORT=$(( 20000 + RANDOM % 40000 ))
                if [[ -z "${USED_TCP[$SOCKS_PORT]:-}" ]] && ! tcp_listen "$SOCKS_PORT"; then break; fi
            done
        fi
        valid_port "$SOCKS_PORT" || die "SOCKS_PORT=$SOCKS_PORT — некорректный порт."
        if [[ -n "${USED_TCP[$SOCKS_PORT]:-}" ]]; then
            die "Порт SOCKS5 $SOCKS_PORT совпадает с портом «${USED_TCP[$SOCKS_PORT]}»." "Задай другой SOCKS_PORT или не задавай — выберется сам."
        fi
        USED_TCP[$SOCKS_PORT]="SOCKS5"
        SOCKS_USER="${SOCKS_USER:-proxy$(openssl rand -hex 3)}"
        # Только латиница и цифры, чтобы URL не ломался
        SOCKS_PASS="${SOCKS_PASS:-$(openssl rand -hex 16)}"
        if [[ ! "$SOCKS_USER" =~ ^[A-Za-z0-9_-]{3,32}$ || ! "$SOCKS_PASS" =~ ^[A-Za-z0-9]{8,64}$ ]]; then
            die "SOCKS_USER/SOCKS_PASS: только латиница и цифры (логин 3–32, пароль 8–64 символа)." "Не задавай их — сгенерируются сами."
        fi
        info "Порт $SOCKS_PORT, логин $SOCKS_USER, пароль — сгенерированы автоматически."
    fi
fi
# Необязательная проверка: достаёт ли этот сервер до ноды, которой нужен прокси.
# Ловим две частые ошибки: указан адрес панели или адрес самого этого сервера.
socks_node_addr_ok() {
    SOCKS_NODE_ADDR="${SOCKS_NODE_ADDR// /}"
    if [[ -z "$SOCKS_NODE_ADDR" ]]; then return 0; fi
    if [[ "$SOCKS_NODE_ADDR" != *:* ]]; then SOCKS_NODE_ADDR="$SOCKS_NODE_ADDR:2222"; fi
    local h="${SOCKS_NODE_ADDR%:*}"
    if [[ -n "$PANEL_IP" && ( "$h" == "$PANEL_IP" || "$h" == "${PANEL_HOST:-}" ) ]]; then
        warn "$h — это адрес ПАНЕЛИ. Здесь нужен адрес НОДЫ, до которой панель не достаёт (её IP:Node Port)."
        return 1
    fi
    if [[ -n "$SERVER_IP" && "$h" == "$SERVER_IP" ]]; then
        warn "$h — это адрес ЭТОГО сервера. Прокси на той же ноде не поможет: если панель не достаёт до ноды,"
        warn "она не достанет и до прокси на ней. Ставь SOCKS5 на ДРУГОЙ сервер, до которого панель достаёт."
        return 1
    fi
    return 0
}
if [[ $SOCKS5 == y ]]; then
    if [[ -z "${SOCKS_NODE_ADDR+x}" ]]; then
        echo "Прокси ставится на сервер-ПОСРЕДНИК (этот), а нужен он ДРУГОЙ ноде — той, до которой панель не достаёт."
        while true; do
            tty_read SOCKS_NODE_ADDR "IP:порт той ноды, например 203.0.113.10:2222 — проверю, видит ли её этот сервер (Enter — пропустить): "
            if socks_node_addr_ok; then break; fi
        done
    elif ! socks_node_addr_ok; then
        warn "SOCKS_NODE_ADDR=$SOCKS_NODE_ADDR — проверка связи с нодой пропущена."
        SOCKS_NODE_ADDR=""
    fi
fi
SOCKS_NODE_ADDR="${SOCKS_NODE_ADDR:-}"

# ── DNS-проверки ─────────────────────────────────────────────
head_ "Проверка DNS"
info "IP сервера: ${SERVER_ADDR:-не определён}"
if [[ $USE_HY2   == y ]]; then check_dns "$HY2_DOMAIN"; fi
if [[ $SELFSTEAL == y ]]; then check_dns "$SELFSTEAL_DOMAIN"; fi
if [[ $USE_HY2 == n && $SELFSTEAL == n ]]; then info "Домены не требуются."; fi

# ── Подтверждение ────────────────────────────────────────────
head_ "Проверь параметры"
yn() { if [[ $1 == y ]]; then echo "да"; else echo "нет"; fi; }
cat <<EOF
  Пользователь      : $NEW_USER
  SSH-порт          : $SSH_PORT (сейчас: ${CURRENT_SSH_PORTS% })
  SSH-ключ          : ${SSH_PUBKEY:0:40}...
  Имя ноды          : $NODE_TAG
  SECRET_KEY        : ${SECRET_KEY:0:12}... (${#SECRET_KEY} симв.)
  Node Port         : $NODE_PORT ${PANEL_IP:+(только с $PANEL_IP${PANEL_HOST:+ = $PANEL_HOST})}
  VLESS TCP         : $(yn $USE_TCP)${TCP_PORT:+, порт $TCP_PORT/tcp}
  VLESS XHTTP       : $(yn $USE_XHTTP)${XHTTP_PORT:+, порт $XHTTP_PORT/tcp}
  VLESS gRPC        : $(yn $USE_GRPC)${GRPC_PORT:+, порт $GRPC_PORT/tcp}
  Мост (каскад)     : $(yn $USE_BRIDGE)${BRIDGE_PORT:+, порт $BRIDGE_PORT/tcp}${RU_ADDR:+, RU-сервер $RU_ADDR}
  Hysteria2         : $(yn $USE_HY2)${HY2_PORT:+, порт $HY2_PORT/udp, домен $HY2_DOMAIN}
  Selfsteal         : $(yn $SELFSTEAL)${SELFSTEAL_DOMAIN:+, $SELFSTEAL_DOMAIN → 127.0.0.1:$SELFSTEAL_PORT}
  E-mail (LE)       : ${CERT_EMAIL:-—}
  Адреса сервера    : IPv4 ${SERVER_IP:-нет}, IPv6 ${SERVER_IP6:-нет}, WARP: $(yn "$USE_WARP")
  SOCKS5 для панели : $(yn $SOCKS5)${SOCKS_PORT:+, порт $SOCKS_PORT/tcp, логин $SOCKS_USER}
EOF
if [[ $USE_REALITY == y && $SELFSTEAL == n ]]; then echo "  Reality SNI       : $REALITY_SNI"; fi
echo
if [[ "${ASSUME_YES:-}" != 1 ]]; then
    GO=""; ask_yn GO "Всё верно, начинаем? Дальше всё пойдёт автоматически" y
    [[ $GO == y ]] || die "Отменено пользователем." "Запусти скрипт снова; на вопрос «Использовать прошлые ответы?» ответь n, чтобы ввести всё заново."
fi

# Запоминаем ответы для повторного запуска на этом сервере (пароль пользователя не сохраняется).
# Файл только для root: в нём SECRET_KEY, как и в docker-compose.yml ноды.
{
    for v in NEW_USER SSH_PORT SSH_PUBKEY SECRET_KEY NODE_PORT PROTOCOLS TCP_PORT XHTTP_PORT GRPC_PORT \
             HY2_PORT HY2_DOMAIN SELFSTEAL SELFSTEAL_DOMAIN SELFSTEAL_PORT REALITY_SNI CERT_EMAIL SOCKS5 SOCKS_NODE_ADDR USE_WARP NODE_TAG BRIDGE_PORT RU_API_PORT; do
        if [[ -n "${!v+x}" ]]; then printf '%s=%q\n' "$v" "${!v}"; fi
    done
    printf 'PANEL_IP=%q\n' "${PANEL_INPUT:-}"
    if [[ $USE_BRIDGE == y || $IPV6_ONLY == y ]]; then printf 'RU_ADDR=%q\n' "$RU_ADDR"; fi
} > "$ANSWERS_FILE"
chmod 600 "$ANSWERS_FILE"

# С этого момента обрыв SSH не убивает установку:
# SIGHUP игнорируется, весь вывод дублируется в лог (tee не падает, если терминал пропал).
INSTALL_LOG="/var/log/node-setup.log"
echo "===== $(date '+%F %T') node_setup.sh =====" >> "$INSTALL_LOG"
trap '' HUP
exec > >(tee -a --output-error=warn "$INSTALL_LOG") 2>&1
info "Если SSH отвалится — установка продолжится. Следить: tail -f $INSTALL_LOG"

# ── Проверка ресурсов и занятых портов ───────────────────────
head_ "Предварительная проверка"
FREE_MB="$(df -Pm / | awk 'NR==2{print $4}')"
if (( FREE_MB < 2000 )); then
    die "На диске свободно всего ${FREE_MB} МБ." "Нужно минимум 2 ГБ: очисти диск (apt clean, docker system prune -a) или возьми тариф побольше."
fi

# На сервере должна работать только эта установка: останавливаем ВСЕ контейнеры.
# Наши (remnanode, selfsteal-caddy) скрипт поднимет заново ниже; чужим отключаем автозапуск,
# чтобы после перезагрузки они не заняли порты. Данные контейнеров не удаляются.
if command -v docker >/dev/null && docker info >/dev/null 2>&1; then
    RUNNING_ALL="$(docker ps -q)"
    if [[ -n "$RUNNING_ALL" ]]; then
        info "Останавливаю все Docker-контейнеры ($(echo "$RUNNING_ALL" | wc -w) шт.)..."
        # shellcheck disable=SC2086
        docker stop $RUNNING_ALL >/dev/null || warn "Часть контейнеров не остановилась — проверь: docker ps"
    fi
    FOREIGN_CONTAINERS=""
    while read -r cid cname; do
        [[ -n "$cid" ]] || continue
        case "$cname" in
            remnanode|selfsteal-caddy|certbot|socks5-proxy) ;;
            *) docker update --restart=no "$cid" >/dev/null 2>&1 || true
               FOREIGN_CONTAINERS+="$cname " ;;
        esac
    done < <(docker ps -a --format '{{.ID}} {{.Names}}')
    if [[ -n "$FOREIGN_CONTAINERS" ]]; then
        warn "Сторонние контейнеры остановлены, автозапуск отключён: $FOREIGN_CONTAINERS"
        warn "(не удалены; удалить вручную при желании: docker rm <имя>)"
    fi
    success "Docker-контейнеры остановлены."
fi

for p in "${!USED_TCP[@]}"; do
    if [[ "$p" != "$SSH_PORT" ]]; then check_port_free tcp "$p" "${USED_TCP[$p]}"; fi
done
if [[ $NEED_80 == y ]]; then check_port_free tcp 80 "выпуск сертификатов"; fi
if [[ $USE_HY2 == y ]]; then check_port_free udp "$HY2_PORT" "Hysteria2"; fi
# shellcheck disable=SC2076  # намеренно буквальное совпадение порта в списке
if [[ ! " $CURRENT_SSH_PORTS " =~ " $SSH_PORT " ]]; then check_port_free tcp "$SSH_PORT" "новый SSH"; fi
success "Диск: ${FREE_MB} МБ свободно, нужные порты свободны."

# ============================================================
#  2. ОБНОВЛЕНИЕ СИСТЕМЫ
# ============================================================
head_ "Обновление системы"

# NEEDRESTART_SUSPEND — чтобы apt не перезапускал службы (сеть, ssh) посреди установки
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1
APT_OPTS=(-y -qq -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# Длинный вывод apt/docker пишем только в лог, на экран — статус
run_logged() { # run_logged <описание> <решение при ошибке> <команда...>
    local desc=$1 sol=$2 out rc=0; shift 2
    info "$desc..."
    out="$(mktemp)"
    retry 3 "$@" >"$out" 2>&1 || rc=$?
    cat "$out" >> "$INSTALL_LOG"
    if (( rc != 0 )); then
        show_output "$out" 15
        rm -f "$out"
        fail "$desc — не удалось." "$sol"
    fi
    rm -f "$out"
}

# show_output <файл> <строк> — показать хвост вывода упавшей команды
show_output() {
    echo "------ вывод команды (последние строки) ------"
    tail -n "$2" "$1" || true
    echo "----------------------------------------------"
}

# ensure_image <образ:тег> — скачать образ; если Docker Hub недоступен или упёрся в лимит,
# взять его через зеркала (по мотивам selfsteal.sh DigneZzZ). mirror.gcr.io — кэш Google,
# не расходует лимит Docker Hub. Образ перетегируется в обычное имя, compose его использует.
DOCKER_MIRRORS=(mirror.gcr.io dockerhub.timeweb.cloud huecker.io)
ensure_image() {
    local ref=$1 repo tag path m src out
    info "Загрузка образа $ref..."
    out="$(mktemp)"
    if retry 2 docker pull -q "$ref" >"$out" 2>&1; then
        cat "$out" >> "$INSTALL_LOG"; rm -f "$out"; return 0
    fi
    cat "$out" >> "$INSTALL_LOG"
    warn "Docker Hub не отдал $ref — пробую зеркала..."
    repo="${ref%:*}"; tag="${ref##*:}"
    if [[ "$repo" == */* ]]; then path="$repo"; else path="library/$repo"; fi
    for m in "${DOCKER_MIRRORS[@]}"; do
        src="$m/$path:$tag"
        if docker pull -q "$src" >>"$INSTALL_LOG" 2>&1 && docker tag "$src" "$ref" >>"$INSTALL_LOG" 2>&1; then
            docker rmi "$src" >/dev/null 2>&1 || true
            success "Образ $ref получен через зеркало $m"
            rm -f "$out"; return 0
        fi
    done
    if docker image inspect "$ref" >/dev/null 2>&1; then
        warn "Не удалось обновить $ref — использую уже скачанную версию."
        rm -f "$out"; return 0
    fi
    show_output "$out" 5; rm -f "$out"
    fail "Не удалось скачать образ $ref ни с Docker Hub, ни с зеркал." \
        "Проверь интернет на сервере (curl -I https://registry-1.docker.io). При лимите Docker Hub подожди ~6 часов или выполни: docker login"
}

# Ждём, пока закончится другой apt (автообновление или apt, запущенный в другом окне).
# Смотрим по командной строке, а не по имени: фоновый помощник
# «unattended-upgrade-shutdown --wait-for-signal» тоже называется unattended-upgr,
# но работает постоянно и apt не занимает — его ждать не нужно.
APT_BUSY_RE='(^|/)(apt|apt-get|aptitude|dpkg)( |$)|/usr/bin/unattended-upgrade( |$)'
apt_busy()      { pgrep -f "$APT_BUSY_RE" >/dev/null 2>&1; }
apt_free()      { ! apt_busy; }
apt_busy_list() { pgrep -af "$APT_BUSY_RE" 2>/dev/null || true; }
if apt_busy; then
    info "Сейчас на сервере работает другой apt — жду его завершения (до 10 минут):"
    apt_busy_list | sed 's/^/          /'
    info "Если это apt в другом окне (например, висит окно «Which services should be restarted?») — закрой его, и установка сразу продолжится."
    if ! wait_until 600 apt_free; then
        warn "apt так и не освободился — останавливаю автообновление Ubuntu."
        systemctl stop unattended-upgrades apt-daily.service apt-daily-upgrade.service 2>/dev/null || true
        pkill -f '/usr/bin/unattended-upgrade( |$)' 2>/dev/null || true
        sleep 5
        if apt_busy; then
            warn "apt всё ещё занят другим процессом:"
            apt_busy_list | sed 's/^/          /'
            warn "Заверши его в своём окне или: sudo kill <PID из списка> && sudo dpkg --configure -a"
        fi
    fi
fi
systemctl stop apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
systemctl disable --now unattended-upgrades 2>/dev/null || true
dpkg --configure -a >>"$INSTALL_LOG" 2>&1 || true

APT_FIX="Если apt занят другим окном — заверши его (ps -o pid,args -C apt,apt-get,dpkg; sudo kill <PID>). Затем: sudo dpkg --configure -a && sudo apt-get -f install. Проверь интернет: ping -c3 8.8.8.8"
run_logged "Обновление списка пакетов" "$APT_FIX" apt-get update -qq -o DPkg::Lock::Timeout=600
run_logged "Обновление пакетов (может занять 5–10 минут)" "$APT_FIX" apt-get upgrade "${APT_OPTS[@]}"
run_logged "Установка утилит" "$APT_FIX" \
    apt-get install "${APT_OPTS[@]}" curl ca-certificates openssl jq ufw cron iproute2 procps iputils-ping logrotate
run_logged "Очистка" "$APT_FIX" apt-get autoremove "${APT_OPTS[@]}"
apt-get clean
systemctl enable --now cron >/dev/null 2>&1 || true
success "Система обновлена."

# ============================================================
#  3. DOCKER
# ============================================================
head_ "Docker"

# Если сеть хостера в диапазоне 172.16–31.x, стандартная сеть Docker (172.17.0.0/16)
# конфликтует с ней и сервер теряет связь. Тогда задаём Docker другой диапазон.
HOST_ROUTES="$(ip -4 route 2>/dev/null || true)"
if [[ ! -f /etc/docker/daemon.json ]] && grep -qE '(^|[[:space:]])172\.(1[6-9]|2[0-9]|3[01])\.' <<<"$HOST_ROUTES" \
   && ! ip -4 addr show docker0 &>/dev/null; then
    mkdir -p /etc/docker
    cat > /etc/docker/daemon.json <<'EOF'
{
  "bip": "10.254.0.1/24",
  "default-address-pools": [{ "base": "10.253.0.0/16", "size": 24 }]
}
EOF
    warn "Сеть хостера в 172.16.0.0/12 — Docker настроен на 10.253.0.0/16, чтобы не было конфликта."
fi

install_docker() {
    curl -fsSL https://get.docker.com -o /tmp/get-docker.sh && sh /tmp/get-docker.sh
}
if command -v docker &>/dev/null; then
    success "Docker уже установлен: $(docker --version)"
else
    run_logged "Установка Docker" \
        "Проверь доступ к download.docker.com: curl -I https://download.docker.com" install_docker
    success "Docker установлен: $(docker --version)"
fi
systemctl enable --now docker >/dev/null 2>&1 || true
if ! wait_until 30 docker info; then
    systemctl restart docker || true
    wait_until 30 docker info || die "Docker не запускается." \
        "Посмотри причину: journalctl -u docker --no-pager | tail -30. Если это LXC — попроси хостера включить для контейнера nesting и keyctl."
fi
if ! docker compose version &>/dev/null; then
    run_logged "Установка docker compose" "$APT_FIX" apt-get install "${APT_OPTS[@]}" docker-compose-plugin
fi
success "$(docker compose version)"

# В LXC Docker может запуститься, но не суметь создать контейнер — ловим это сразу
VIRT="$(systemd-detect-virt 2>/dev/null || true)"
if [[ "$VIRT" == lxc* || "$VIRT" == openvz ]]; then
    ensure_image hello-world:latest
    LXC_OUT="$(mktemp)"
    if ! docker run --rm --network host hello-world >"$LXC_OUT" 2>&1; then
        cat "$LXC_OUT" >> "$INSTALL_LOG"; show_output "$LXC_OUT" 6
        die "Docker не может запускать контейнеры внутри $VIRT." \
            "Это настройка хостера. Напиши в поддержку: «Please enable nesting=1 and keyctl=1 for my LXC, I need Docker». Если откажут — нужен KVM-сервер."
    fi
    rm -f "$LXC_OUT"
    success "Docker внутри $VIRT работает."
fi

# ============================================================
#  4. ПОЛЬЗОВАТЕЛЬ И SSH-КЛЮЧ
# ============================================================
head_ "Пользователь $NEW_USER"

if id "$NEW_USER" &>/dev/null; then
    success "Пользователь уже существует."
else
    useradd -m -s /bin/bash "$NEW_USER" || die "Не удалось создать пользователя $NEW_USER." "Выбери другое имя."
    success "Пользователь создан."
fi
if [[ -n "${USER_PASS:-}" ]]; then
    echo "${NEW_USER}:${USER_PASS}" | chpasswd || die "Не удалось задать пароль." "Пароль может быть слишком простым — придумай другой."
    success "Пароль установлен."
fi
usermod -aG sudo,docker "$NEW_USER"
success "'$NEW_USER' в группах sudo и docker."

USER_HOME="$(getent passwd "$NEW_USER" | cut -d: -f6)"
SSH_DIR="${USER_HOME}/.ssh"
AUTH_KEYS="${SSH_DIR}/authorized_keys"
install -d -m 700 -o "$NEW_USER" -g "$NEW_USER" "$SSH_DIR"
touch "$AUTH_KEYS"
if ! grep -qxF "$SSH_PUBKEY" "$AUTH_KEYS"; then echo "$SSH_PUBKEY" >> "$AUTH_KEYS"; fi
chmod 600 "$AUTH_KEYS"; chown "$NEW_USER:$NEW_USER" "$AUTH_KEYS"
success "Ключ добавлен в $AUTH_KEYS"

# ============================================================
#  5. СЕТЕВОЙ ТЮНИНГ (BBR + буферы для QUIC/Hysteria2)
# ============================================================
head_ "Сетевой тюнинг"
modprobe tcp_bbr 2>/dev/null || true
cat > /etc/sysctl.d/99-remnanode.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
# Много одновременных подключений
net.core.somaxconn = 16384
net.ipv4.tcp_max_syn_backlog = 16384
net.ipv4.tcp_syncookies = 1
# Скорость не падает после паузы; обход «чёрных дыр» MTU у мобильных операторов; меньше задержка
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_notsent_lowat = 131072
# Быстрее убирать мёртвые соединения
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.conf.all.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
vm.swappiness = 10
EOF
sysctl --system >/dev/null 2>&1 || true

# Таблица соединений: на маленьких VPS её размер по умолчанию мал для VPN. Только увеличиваем.
RAM_MB="$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)"
CT_NOW="$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || true)"
CT_WANT=$(( RAM_MB < 1500 ? 131072 : 262144 ))
if [[ "$CT_NOW" =~ ^[0-9]+$ ]] && (( CT_NOW < CT_WANT )); then
    echo "net.netfilter.nf_conntrack_max = $CT_WANT" > /etc/sysctl.d/99-remnanode-conntrack.conf
    echo nf_conntrack > /etc/modules-load.d/remnanode-conntrack.conf
    sysctl -p /etc/sysctl.d/99-remnanode-conntrack.conf >/dev/null 2>&1 || true
fi

# Подкачка: без неё при нехватке памяти система убивает ноду. В контейнерах (LXC) её задаёт хостер.
if ! systemd-detect-virt --container --quiet 2>/dev/null && (( RAM_MB < 2100 )) \
   && [[ -z "$(swapon --noheadings --show 2>/dev/null)" && ! -e /swapfile ]] \
   && (( $(df -Pm / | awk 'NR==2{print $4}') > 4000 )); then
    if { fallocate -l 1G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile; } >>"$INSTALL_LOG" 2>&1; then
        echo '/swapfile none swap sw 0 0' >> /etc/fstab
        success "Добавлена подкачка 1 ГБ (мало памяти: ${RAM_MB} МБ)."
    else
        warn "Подкачку создать не удалось — не критично. Мог остаться файл /swapfile, его можно удалить."
    fi
fi

# Журналы не должны забить диск
mkdir -p /etc/systemd/journald.conf.d
printf '[Journal]\nSystemMaxUse=200M\n' > /etc/systemd/journald.conf.d/10-node-setup.conf
systemctl restart systemd-journald >/dev/null 2>&1 || true
cat > /etc/logrotate.d/node-setup <<'EOF'
/var/log/remnanode/*.log /var/log/node-setup.log /var/log/certbot-renew.log {
    daily
    maxsize 50M
    rotate 3
    compress
    missingok
    notifempty
    copytruncate
}
EOF
success "Congestion control: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?')"

# ============================================================
#  6. UFW
# ============================================================
head_ "Firewall (UFW)"

# Сначала разрешаем SSH (текущий и новый порт), потом включаем — чтобы не отрезать себя
for p in $CURRENT_SSH_PORTS; do ufw allow "${p}/tcp" comment 'SSH (current)' >/dev/null; done
ufw allow "${SSH_PORT}/tcp" comment 'SSH' >/dev/null

# Без IPV6=yes ufw не создаёт правила для IPv6
if [[ -n "$SERVER_IP6" && -f /etc/default/ufw ]]; then sed -i 's/^IPV6=.*/IPV6=yes/' /etc/default/ufw; fi
if [[ -n "${PANEL_IP}${PANEL_IP6}${RU_ADDR}" ]]; then
    for a in $PANEL_IP $PANEL_IP6 $RU_ADDR; do
        ufw allow from "$a" to any port "$NODE_PORT" proto tcp comment 'Remnawave panel' >/dev/null
    done
else
    ufw allow "${NODE_PORT}/tcp" comment 'Remnawave node API' >/dev/null
fi
if [[ $USE_TCP   == y ]]; then ufw allow "${TCP_PORT}/tcp"   comment 'VLESS TCP'   >/dev/null; fi
if [[ $USE_XHTTP == y ]]; then ufw allow "${XHTTP_PORT}/tcp" comment 'VLESS XHTTP' >/dev/null; fi
if [[ $USE_GRPC  == y ]]; then ufw allow "${GRPC_PORT}/tcp"  comment 'VLESS gRPC'  >/dev/null; fi
if [[ $USE_HY2   == y ]]; then ufw allow "${HY2_PORT}/udp"   comment 'Hysteria2'   >/dev/null; fi
if [[ $USE_BRIDGE == y ]]; then
    # Мост нужен только RU-серверу — остальным порт закрыт
    if [[ -n "$RU_ADDR" ]]; then ufw allow from "$RU_ADDR" to any port "$BRIDGE_PORT" proto tcp comment 'Bridge from RU' >/dev/null
    else ufw allow "${BRIDGE_PORT}/tcp" comment 'Bridge' >/dev/null; fi
fi
if [[ $NEED_80   == y ]]; then ufw allow 80/tcp comment 'ACME' >/dev/null; fi
if [[ $SOCKS5 == y ]]; then
    # SOCKS5 — только для панели (если её IP известен), иначе для всех; вход всё равно по паролю
    if [[ -n "${PANEL_IP:-}" ]]; then
        ufw allow from "$PANEL_IP" to any port "$SOCKS_PORT" proto tcp comment 'SOCKS5 for panel' >/dev/null
    else
        ufw allow "${SOCKS_PORT}/tcp" comment 'SOCKS5 for panel' >/dev/null
    fi
fi

# ICMP → DROP (как в server_setup.sh)
BEFORE_RULES="/etc/ufw/before.rules"
if [[ ! -f "${BEFORE_RULES}.orig" ]]; then cp "$BEFORE_RULES" "${BEFORE_RULES}.orig"; fi
for t in time-exceeded parameter-problem echo-request; do
    sed -i "s/-A ufw-before-input -p icmp --icmp-type $t -j ACCEPT/-A ufw-before-input -p icmp --icmp-type $t -j DROP/" "$BEFORE_RULES"
done
for t in destination-unreachable time-exceeded parameter-problem echo-request; do
    sed -i "s/-A ufw-before-forward -p icmp --icmp-type $t -j ACCEPT/-A ufw-before-forward -p icmp --icmp-type $t -j DROP/" "$BEFORE_RULES"
done
if ! grep -q "source-quench" "$BEFORE_RULES"; then
    sed -i '/-A ufw-before-input -p icmp --icmp-type echo-request -j DROP/a -A ufw-before-input -p icmp --icmp-type source-quench -j DROP' "$BEFORE_RULES"
fi

UFW_OK=y
if ufw --force enable >>"$INSTALL_LOG" 2>&1 && ufw reload >>"$INSTALL_LOG" 2>&1; then
    success "UFW включён."
else
    UFW_OK=n
    cp "${BEFORE_RULES}.orig" "$BEFORE_RULES" || true
    ufw --force disable >/dev/null 2>&1 || true
    warn "UFW не смог включиться (ядро VPS без нужных модулей) — firewall оставлен выключенным, установка продолжается."
fi

# ============================================================
#  7. HYSTERIA2: СЕРТИФИКАТ + АВТОПРОДЛЕНИЕ
# ============================================================
if [[ $USE_HY2 == y ]]; then
    head_ "Hysteria2: сертификат для $HY2_DOMAIN"

    mkdir -p "$CERTBOT_DIR/certs" "$CERTBOT_DIR/var-lib-letsencrypt"
    cat > "$CERTBOT_DIR/docker-compose.yml" <<'YAML'
services:
  certbot:
    container_name: certbot
    image: certbot/certbot
    network_mode: host
    volumes:
      - ./certs:/etc/letsencrypt
      - ./var-lib-letsencrypt:/var/lib/letsencrypt
YAML

    CERT_FILE="$CERTBOT_DIR/certs/live/$HY2_DOMAIN/fullchain.pem"
    if [[ -f "$CERT_FILE" ]]; then
        success "Сертификат уже есть — пропускаю выпуск."
    else
        ensure_image certbot/certbot:latest

        # certbot --standalone нужен свободный порт 80 — временно останавливаем контейнеры
        RUNNING_CONTAINERS="$(docker ps -q)"
        restore_containers() {
            if [[ -n "${RUNNING_CONTAINERS:-}" ]]; then docker start $RUNNING_CONTAINERS >/dev/null 2>&1 || true; fi
        }
        if [[ -n "$RUNNING_CONTAINERS" ]]; then
            info "Временно останавливаю контейнеры (освобождаю порт 80)..."
            docker stop $RUNNING_CONTAINERS >/dev/null
            trap restore_containers EXIT
        fi
        check_port_free tcp 80 "certbot"

        CERTBOT_EMAIL_ARGS=(--register-unsafely-without-email)
        if [[ -n "$CERT_EMAIL" ]]; then CERTBOT_EMAIL_ARGS=(--email "$CERT_EMAIL"); fi

        info "Запрашиваю сертификат у Let's Encrypt..."
        CERTBOT_RC=0
        CERTBOT_OUT="$(mktemp)"
        docker run --rm \
            -v "$CERTBOT_DIR/certs:/etc/letsencrypt" \
            -v "$CERTBOT_DIR/var-lib-letsencrypt:/var/lib/letsencrypt" \
            --network host \
            certbot/certbot certonly --standalone \
            --non-interactive --agree-tos "${CERTBOT_EMAIL_ARGS[@]}" \
            -d "$HY2_DOMAIN" >"$CERTBOT_OUT" 2>&1 || CERTBOT_RC=$?
        cat "$CERTBOT_OUT" >> "$INSTALL_LOG"

        restore_containers; trap - EXIT
        if [[ $CERTBOT_RC -ne 0 || ! -f "$CERT_FILE" ]]; then
            show_output "$CERTBOT_OUT" 12
            die "Let's Encrypt не выдал сертификат для $HY2_DOMAIN." \
                "1) ${REC}-запись $HY2_DOMAIN должна указывать на ${SERVER_ADDR:-IP сервера} (без прокси Cloudflare). 2) Порт 80 должен быть открыт у хостера. 3) Если в ответе «too many certificates» — лимит Let's Encrypt, подожди 1 час."
        fi
        success "Сертификат выпущен: $CERTBOT_DIR/certs/live/$HY2_DOMAIN/"
    fi

    # Скрипт продления: certbot --standalone нужен порт 80, поэтому на время
    # останавливаем Caddy (Selfsteal); ноду перезапускаем, только если сертификат обновился.
    cat > "$CERTBOT_DIR/renew.sh" <<EOF
#!/usr/bin/env bash
# Автопродление сертификата Hysteria2 (cron: 28-е число каждого месяца)
CERTBOT_DIR="$CERTBOT_DIR"; CADDY_DIR="$CADDY_DIR"; NODE_DIR="$NODE_DIR"; DOMAIN="$HY2_DOMAIN"
EOF
    cat >> "$CERTBOT_DIR/renew.sh" <<'EOF'
echo "===== $(date '+%F %T') renew ====="
CERT="$CERTBOT_DIR/certs/live/$DOMAIN/fullchain.pem"
before=$(readlink -f "$CERT" 2>/dev/null)
[ -f "$CADDY_DIR/docker-compose.yml" ] && docker compose -f "$CADDY_DIR/docker-compose.yml" stop
cd "$CERTBOT_DIR" && docker compose run --rm certbot renew
rc=$?
[ -f "$CADDY_DIR/docker-compose.yml" ] && docker compose -f "$CADDY_DIR/docker-compose.yml" start
after=$(readlink -f "$CERT" 2>/dev/null)
if [ "$before" != "$after" ]; then
    echo "Сертификат обновлён — перезапускаю remnanode"
    docker compose -f "$NODE_DIR/docker-compose.yml" restart remnanode
fi
exit $rc
EOF
    chmod +x "$CERTBOT_DIR/renew.sh"

    CRON_LINE="0 0 28 * * $CERTBOT_DIR/renew.sh >> /var/log/certbot-renew.log 2>&1"
    { crontab -l 2>/dev/null | grep -vF "certbot renew" | grep -vF "$CERTBOT_DIR/renew.sh" || true; echo "$CRON_LINE"; } | crontab -
    cron_has "$CERTBOT_DIR/renew.sh" \
        || die "Не удалось добавить задание в cron." "Добавь вручную: (crontab -l; echo '$CRON_LINE') | crontab -"
    success "Cron: продление 28-го числа каждого месяца ($CERTBOT_DIR/renew.sh)"
fi

# ============================================================
#  8. НОДА REMNAWAVE — docker-compose.yml заполняется автоматически
# ============================================================
head_ "Remnanode"

mkdir -p "$NODE_DIR"
if [[ -s "$NODE_DIR/docker-compose.yml" ]]; then
    cp "$NODE_DIR/docker-compose.yml" "$NODE_DIR/docker-compose.yml.bak.$(date +%s)"
fi

mkdir -p /var/log/remnanode
# В LXC нельзя поднять лимит файлов выше, чем разрешил хостер, — иначе контейнер не стартует
NOFILE=1048576
if [[ "$VIRT" == lxc* || "$VIRT" == openvz ]]; then
    HARD="$(ulimit -Hn)"
    if [[ "$HARD" =~ ^[0-9]+$ ]] && (( HARD < NOFILE )); then NOFILE=$HARD; fi
fi
{
cat <<YAML
services:
  remnanode:
    container_name: remnanode
    hostname: remnanode
    image: remnawave/node:latest
    network_mode: host
    restart: always
    cap_add:
      - NET_ADMIN
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }
    ulimits:
      nofile:
        soft: ${NOFILE}
        hard: ${NOFILE}
    environment:
      NODE_PORT: "${NODE_PORT}"
      SECRET_KEY: "${SECRET_KEY}"
    volumes:
      - '/var/log/remnanode:/var/log/remnanode'
YAML
if [[ $USE_HY2 == y ]]; then
cat <<YAML
      - '${CERTBOT_DIR}/certs:/etc/letsencrypt:ro'
YAML
fi
} > "$NODE_DIR/docker-compose.yml"
chmod 600 "$NODE_DIR/docker-compose.yml"
docker compose -f "$NODE_DIR/docker-compose.yml" config -q >>"$INSTALL_LOG" 2>&1 \
    || die "docker-compose.yml ноды получился некорректным." "Пришли вывод: docker compose -f $NODE_DIR/docker-compose.yml config"
success "Создан $NODE_DIR/docker-compose.yml"

ensure_image remnawave/node:latest
run_logged "Запуск remnanode" "Смотри: docker compose -f $NODE_DIR/docker-compose.yml logs" \
    docker compose -f "$NODE_DIR/docker-compose.yml" up -d --force-recreate

node_ready() {
    [[ "$(docker inspect -f '{{.State.Running}} {{.State.Restarting}}' remnanode 2>/dev/null)" == "true false" ]] \
        && tcp_listen "$NODE_PORT"
}
info "Жду, пока нода поднимет порт $NODE_PORT (до 60 с)..."
if wait_until 60 node_ready; then
    success "remnanode работает и слушает порт $NODE_PORT."
else
    echo "------ логи remnanode ------"; docker logs --tail 20 remnanode 2>&1 || true; echo "----------------------------"
    die "remnanode не запустился." \
        "Чаще всего — неверный SECRET_KEY: в панели Nodes → Management → Copy docker-compose.yml, скопируй SECRET_KEY заново и запусти скрипт ещё раз."
fi

# ============================================================
#  9. SELFSTEAL — Caddy с сайтом-заглушкой (без ручных шагов)
# ============================================================
# Шаблоны сайтов: github.com/DigneZzZ/remnawave-scripts/sni-templates (MIT, автор DigneZzZ).
# Шаблон выбирается случайно (или SELFSTEAL_TEMPLATE=<имя>) и уникализируется под каждую установку.
CADDY_VERSION="2.11.7"
SELFSTEAL_TEMPLATES=(10gag convertit converter downloader filecloud games-site modmanager speedtest YouTube 503-1 503-2)
TEMPLATES_URL="https://codeload.github.com/DigneZzZ/remnawave-scripts/tar.gz/refs/heads/main"

caddy_cert_ready() {
    compgen -G "$CADDY_DIR/data/caddy/certificates/*/$SELFSTEAL_DOMAIN/$SELFSTEAL_DOMAIN.crt" >/dev/null
}
caddy_https_ok() {
    [[ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
        --resolve "$SELFSTEAL_DOMAIN:$SELFSTEAL_PORT:127.0.0.1" "https://$SELFSTEAL_DOMAIN:$SELFSTEAL_PORT/")" == 200 ]]
}

# Уникализация шаблона (по мотивам randomize_template из selfsteal.sh DigneZzZ):
# своё название/цвет/описание, убраны следы источника и внешние запросы, байтовый «шум».
randomize_site() { # randomize_site <папка сайта>
    local dir=$1 f
    local adjs=(Swift Bright Lumen Nimbus Vivid Prime Atlas Pulse Nova Quartz Onyx Vertex Cobalt Ember Drift Solace Zephyr Apex Halcyon Meridian Aero Cedar Indigo Mistral)
    local nouns=(Cloud Vault Hub Forge Works Studio Labs Stream Desk Space Grid Port Wave Loop Stack Nest Spark Core Pixel Harbor Bay Field Crest Point)
    local descs=("Fast, simple and secure." "Your files, anywhere you go." "Built for speed and privacy." "Reliable service, every day." "Modern tools that just work." "Simple. Fast. Yours.")
    local brand="${adjs[RANDOM % ${#adjs[@]}]} ${nouns[RANDOM % ${#nouns[@]}]}"
    local short="${brand%% *}"
    local desc="${descs[RANDOM % ${#descs[@]}]}"
    local deg=$(( (RANDOM % 300) + 30 )) sat=$(( (RANDOM % 30) + 90 )) hue=$(( RANDOM % 360 ))
    local ver; ver="$(openssl rand -hex 3)"

    # 1. следы источника: README, лицензии, source maps
    find "$dir" -type f \( -iname '*.md' -o -iname 'LICENSE*' -o -iname '*.map' -o -iname '.git*' \) -delete 2>/dev/null || true

    # 2. HTML: заголовок, бренд, описание, без Google Fonts и внешних запросов, свой цвет
    while IFS= read -r -d '' f; do
        sed -i "s#<title>[^<]*</title>#<title>${brand}</title>#" "$f" 2>/dev/null || true
        sed -i "s#MyWebSite#${brand}#g; s#MySite#${short}#g" "$f" 2>/dev/null || true
        sed -i "s#\(name=[\"']description[\"'][^>]*content=\)[\"'][^\"']*[\"']#\1\"${desc}\"#Ig" "$f" 2>/dev/null || true
        sed -i "/fonts\.googleapis\.com/d; /fonts\.gstatic\.com/d" "$f" 2>/dev/null || true
        sed -i "s#https\?://api\.ipify\.org[^\"')]*#/_s/ip#g" "$f" 2>/dev/null || true
        sed -i "s#/vite\.svg#/favicon.svg#g" "$f" 2>/dev/null || true
        sed -i -E "s#((href|src)=\"[^\"]*\.(css|js))(\?[^\"]*)?\"#\1?v=${ver}\"#g" "$f" 2>/dev/null || true
        sed -i "s#</head>#<style>html{filter:hue-rotate(${deg}deg) saturate(${sat}%)}img,picture,video,svg,canvas{filter:hue-rotate(-${deg}deg)}</style><!-- $(openssl rand -hex 6) --></head>#I" "$f" 2>/dev/null || true
    done < <(find "$dir" -type f -iname '*.html' -print0 2>/dev/null)

    # 3. CSS/JS: убрать внешний запрос IP + байтовый «шум»
    while IFS= read -r -d '' f; do
        sed -i "s#https\?://api\.ipify\.org[^\"')]*#/_s/ip#g" "$f" 2>/dev/null || true
        printf '\n/* %s */\n' "$(openssl rand -hex 6)" >> "$f" 2>/dev/null || true
    done < <(find "$dir" -type f \( -iname '*.css' -o -iname '*.js' \) -print0 2>/dev/null)

    # 4. своя иконка и название в manifest
    cat > "$dir/favicon.svg" <<SVG
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="hsl(${hue},68%,50%)"/><circle cx="32" cy="32" r="13" fill="hsl($(( (hue + 45) % 360 )),72%,90%)"/></svg>
SVG
    while IFS= read -r -d '' f; do
        sed -i "s#MyWebSite#${brand}#g; s#MySite#${short}#g" "$f" 2>/dev/null || true
    done < <(find "$dir" -type f \( -iname '*.webmanifest' -o -iname 'manifest.json' \) -print0 2>/dev/null)

    SITE_BRAND="$brand"
}

# Запасная страница — если шаблоны не скачались (нет доступа к GitHub)
write_builtin_page() { # write_builtin_page <файл>
    local brands=("Northwind Labs" "Lumora Studio" "Brightpath Cloud" "Vectorly" "Cloudnest" "Harborline Systems" "Quantix Data" "Stellar Forge")
    local brand="${brands[RANDOM % ${#brands[@]}]}" hue=$((RANDOM % 360)) year
    year="$(date +%Y)"
    cat > "$1" <<EOF
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${brand} — Cloud infrastructure for growing teams</title>
<meta name="description" content="${brand} builds reliable cloud infrastructure, storage and analytics for modern businesses.">
<style>
  :root { --accent: hsl(${hue} 65% 45%); --bg: #f7f8fa; --text: #1d2330; --muted: #5b6475; }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { font-family: -apple-system, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; background: var(--bg); color: var(--text); line-height: 1.6; }
  header { display: flex; justify-content: space-between; align-items: center; padding: 20px 6vw; background: #fff; border-bottom: 1px solid #e6e8ee; }
  .logo { font-weight: 700; font-size: 20px; color: var(--accent); }
  nav a { margin-left: 24px; color: var(--muted); text-decoration: none; font-size: 15px; }
  .hero { padding: 96px 6vw 72px; max-width: 900px; }
  .hero h1 { font-size: clamp(32px, 5vw, 52px); line-height: 1.15; margin-bottom: 20px; }
  .hero p { font-size: 19px; color: var(--muted); margin-bottom: 32px; }
  .btn { display: inline-block; background: var(--accent); color: #fff; padding: 14px 28px; border-radius: 8px; text-decoration: none; font-weight: 600; }
  .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(240px, 1fr)); gap: 24px; padding: 0 6vw 96px; }
  .card { background: #fff; border: 1px solid #e6e8ee; border-radius: 12px; padding: 28px; }
  .card h3 { margin-bottom: 8px; }
  .card p { color: var(--muted); font-size: 15px; }
  footer { padding: 32px 6vw; color: var(--muted); font-size: 14px; border-top: 1px solid #e6e8ee; background: #fff; }
</style>
</head>
<body>
<header>
  <div class="logo">${brand}</div>
  <nav><a href="#">Products</a><a href="#">Pricing</a><a href="#">Docs</a><a href="#">Contact</a></nav>
</header>
<section class="hero">
  <h1>Cloud infrastructure that grows with your team</h1>
  <p>Compute, storage and analytics in one place. Deploy in minutes, scale without limits, and pay only for what you use.</p>
  <a class="btn" href="#">Start free trial</a>
</section>
<section class="grid">
  <div class="card"><h3>Fast deployment</h3><p>Launch production-ready environments in under five minutes with our guided setup.</p></div>
  <div class="card"><h3>Secure by default</h3><p>Encryption at rest and in transit, role-based access and audit logs out of the box.</p></div>
  <div class="card"><h3>24/7 support</h3><p>Our engineers are available around the clock to help your team succeed.</p></div>
</section>
<footer>&copy; ${year} ${brand}. All rights reserved.</footer>
</body>
</html>
EOF
    SITE_BRAND="$brand"
}

# Скачать шаблон из репозитория DigneZzZ и уникализировать; при неудаче — запасная страница
install_site_template() { # install_site_template <шаблон>
    local tpl=$1 html="$CADDY_DIR/html" tmpd
    tmpd="$(mktemp -d)"
    info "Загружаю шаблон сайта «$tpl» (DigneZzZ/remnawave-scripts, MIT)..."
    mkdir -p "$tmpd/site"
    if retry 2 curl -fsSL --max-time 120 "$TEMPLATES_URL" -o "$tmpd/repo.tgz" >>"$INSTALL_LOG" 2>&1 \
       && tar -xzf "$tmpd/repo.tgz" -C "$tmpd/site" --wildcards --strip-components=3 "*/sni-templates/$tpl/*" >>"$INSTALL_LOG" 2>&1 \
       && [[ -f "$tmpd/site/index.html" ]]; then
        randomize_site "$tmpd/site"
        rm -rf "$html"; mv "$tmpd/site" "$html"
        echo "$tpl" > "$CADDY_DIR/.template"
        success "Шаблон «$tpl» установлен, уникализирован: «$SITE_BRAND»."
    else
        warn "Не удалось скачать шаблон с GitHub — ставлю встроенную страницу."
        rm -rf "$html"; mkdir -p "$html"
        write_builtin_page "$html/index.html"
        echo "builtin" > "$CADDY_DIR/.template"
    fi
    chmod -R a+rX "$html"
    rm -rf "$tmpd"
}

if [[ $SELFSTEAL == y ]]; then
    head_ "Selfsteal: $SELFSTEAL_DOMAIN → 127.0.0.1:$SELFSTEAL_PORT"

    # Чужая установка в /opt/caddy (например, selfsteal.sh от DigneZzZ) — останавливаем и сохраняем
    if [[ -f "$CADDY_DIR/docker-compose.yml" && ! -f "$CADDY_DIR/.node_setup" ]]; then
        warn "В $CADDY_DIR найдена другая установка Caddy — останавливаю и переношу в ${CADDY_DIR}.bak"
        docker compose -f "$CADDY_DIR/docker-compose.yml" down >/dev/null 2>&1 || true
        rm -rf "${CADDY_DIR}.bak"; mv "$CADDY_DIR" "${CADDY_DIR}.bak"
    fi
    mkdir -p "$CADDY_DIR/html" "$CADDY_DIR/data" "$CADDY_DIR/config"
    touch "$CADDY_DIR/.node_setup"

    # Сайт: при первой установке (или если указан SELFSTEAL_TEMPLATE) — шаблон; при повторном запуске сайт не меняется
    CURRENT_TEMPLATE="$(cat "$CADDY_DIR/.template" 2>/dev/null || true)"
    if [[ -n "${SELFSTEAL_TEMPLATE:-}" && " ${SELFSTEAL_TEMPLATES[*]} " != *" $SELFSTEAL_TEMPLATE "* ]]; then
        die "Неизвестный шаблон SELFSTEAL_TEMPLATE=$SELFSTEAL_TEMPLATE" "Доступны: ${SELFSTEAL_TEMPLATES[*]}"
    fi
    if [[ -n "${SELFSTEAL_TEMPLATE:-}" && "$SELFSTEAL_TEMPLATE" != "$CURRENT_TEMPLATE" ]]; then
        install_site_template "$SELFSTEAL_TEMPLATE"
    elif [[ -z "$CURRENT_TEMPLATE" || "$CURRENT_TEMPLATE" == builtin || ! -f "$CADDY_DIR/html/index.html" ]]; then
        install_site_template "${SELFSTEAL_TEMPLATES[RANDOM % ${#SELFSTEAL_TEMPLATES[@]}]}"
    else
        success "Сайт уже установлен (шаблон «$CURRENT_TEMPLATE») — оставляю как есть."
    fi

    # Caddyfile: сайт слушает только 127.0.0.1:${SELFSTEAL_PORT} (туда ходит Reality),
    # порт 80 — наружу, для выпуска сертификата и редиректа.
    # E-mail — только внутри issuer acme (рядом с ним Caddy не допускает «tls <email>»).
    # admin off — без него Caddy в network_mode: host может уйти в цикл перезапусков.
    # Без IPv4 порт 80 должен слушать IPv6, иначе Let's Encrypt не достучится
    CADDY_PUBLIC_BIND="0.0.0.0"
    if [[ $IPV6_ONLY == y ]]; then CADDY_PUBLIC_BIND="[::]"; fi
    CADDY_ACME_EMAIL=""
    if [[ -n "$CERT_EMAIL" ]]; then CADDY_ACME_EMAIL=$'\t\t\temail '"$CERT_EMAIL"$'\n'; fi
    cat > "$CADDY_DIR/Caddyfile" <<EOF
{
	https_port ${SELFSTEAL_PORT}
	default_bind 127.0.0.1
	auto_https disable_redirects
	admin off
	servers {
		protocols h1 h2
	}
}

http://${SELFSTEAL_DOMAIN} {
	bind ${CADDY_PUBLIC_BIND}
	redir https://${SELFSTEAL_DOMAIN}{uri} permanent
}

https://${SELFSTEAL_DOMAIN} {
	tls {
		issuer acme {
${CADDY_ACME_EMAIL}			disable_tlsalpn_challenge
		}
	}
	encode gzip
	header {
		-Server
		X-Content-Type-Options "nosniff"
		X-Frame-Options "SAMEORIGIN"
		X-XSS-Protection "1; mode=block"
	}
	root * /var/www/html
	try_files {path} /index.html
	file_server
}

:${SELFSTEAL_PORT} {
	tls internal
	respond 204
}

:80 {
	bind ${CADDY_PUBLIC_BIND}
	respond 204
}
EOF

    cat > "$CADDY_DIR/docker-compose.yml" <<YAML
services:
  caddy:
    image: caddy:${CADDY_VERSION}
    container_name: selfsteal-caddy
    network_mode: host
    restart: always
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./html:/var/www/html:ro
      - ./data:/data
      - ./config:/config
YAML

    ensure_image "caddy:${CADDY_VERSION}"
    CADDY_OUT="$(mktemp)"
    if ! docker run --rm --network host -v "$CADDY_DIR/Caddyfile:/etc/caddy/Caddyfile:ro" "caddy:${CADDY_VERSION}" \
            caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >"$CADDY_OUT" 2>&1; then
        cat "$CADDY_OUT" >> "$INSTALL_LOG"
        show_output "$CADDY_OUT" 10
        die "Caddyfile не прошёл проверку." "Пришли вывод выше — это ошибка скрипта."
    fi
    cat "$CADDY_OUT" >> "$INSTALL_LOG"; rm -f "$CADDY_OUT"
    run_logged "Запуск Caddy" "Смотри: docker logs selfsteal-caddy" \
        docker compose -f "$CADDY_DIR/docker-compose.yml" up -d --force-recreate --remove-orphans

    info "Жду сертификат Let's Encrypt для $SELFSTEAL_DOMAIN (до 3 минут)..."
    if wait_until 180 caddy_cert_ready && wait_until 30 caddy_https_ok; then
        success "Selfsteal работает внутри сервера (127.0.0.1:$SELFSTEAL_PORT), сертификат получен."
        info "В браузере https://$SELFSTEAL_DOMAIN откроется после применения профиля в панели (порт 443 — это Xray Reality)."
    else
        echo "------ логи Caddy ------"; docker logs --tail 15 selfsteal-caddy 2>&1 || true; echo "------------------------"
        warn "Сертификат для $SELFSTEAL_DOMAIN пока не получен. Caddy продолжит пытаться сам."
        warn "Проверь: ${REC}-запись $SELFSTEAL_DOMAIN → ${SERVER_ADDR:-IP сервера}, порт 80 открыт у хостера."
    fi
fi

# ============================================================
#  9b. SOCKS5 ДЛЯ ПАНЕЛИ (этот сервер — посредник для другой ноды)
# ============================================================
# gost (github.com/go-gost/gost) в Docker, вход по логину и паролю.
# Ошибки SOCKS5 не останавливают установку ноды — нода от него не зависит.
SOCKS_OK=n
# Доступна ли нода с этого сервера: time_connect > 0 только если TCP-соединение установилось.
# (Код ошибки curl через прокси не годится: и «нет связи», и «нода отвечает» дают одно и то же.)
node_tcp_ok() {
    local t
    t="$(curl -s -o /dev/null -w '%{time_connect}' --connect-timeout 8 --max-time 9 "telnet://$1" </dev/null 2>/dev/null || true)"
    [[ -n "$t" && "$t" != 0 && "$t" != 0.000000 ]]
}

if [[ $SOCKS5 == y ]]; then
    head_ "SOCKS5 для панели: порт $SOCKS_PORT"
    mkdir -p "$SOCKS_DIR"
    cat > "$SOCKS_DIR/docker-compose.yml" <<YAML
services:
  socks5:
    image: ${GOST_IMAGE}
    container_name: socks5-proxy
    network_mode: host
    restart: always
    command: ["-L", "socks5://${SOCKS_USER}:${SOCKS_PASS}@:${SOCKS_PORT}"]
    logging:
      driver: json-file
      options: { max-size: "5m", max-file: "2" }
YAML
    printf 'OLD_SOCKS_PORT=%q\nOLD_SOCKS_USER=%q\nOLD_SOCKS_PASS=%q\n' "$SOCKS_PORT" "$SOCKS_USER" "$SOCKS_PASS" > "$SOCKS_DIR/.env"
    chmod 600 "$SOCKS_DIR/docker-compose.yml" "$SOCKS_DIR/.env"

    ensure_image "$GOST_IMAGE"
    SOCKS_RC=0
    docker compose -f "$SOCKS_DIR/docker-compose.yml" up -d --force-recreate >>"$INSTALL_LOG" 2>&1 || SOCKS_RC=$?
    if (( SOCKS_RC != 0 )) || ! wait_until 20 tcp_listen "$SOCKS_PORT"; then
        echo "------ логи SOCKS5 ------"; docker logs --tail 15 socks5-proxy 2>&1 || true; echo "-------------------------"
        warn "SOCKS5 не запустился — нода от этого не зависит. Логи: docker logs socks5-proxy"
    else
        PROXY_LOCAL="socks5h://${SOCKS_USER}:${SOCKS_PASS}@127.0.0.1:${SOCKS_PORT}"
        if curl -s -o /dev/null --max-time 10 -x "socks5h://${SOCKS_USER}:wrong-password@127.0.0.1:${SOCKS_PORT}" https://www.google.com; then
            # Пускает без правильного пароля — открытый прокси опасен, выключаем
            docker compose -f "$SOCKS_DIR/docker-compose.yml" down >/dev/null 2>&1 || true
            warn "SOCKS5 принял неверный пароль — остановлен из соображений безопасности. Пришли: docker logs socks5-proxy"
        else
            SOCKS_OK=y
            success "SOCKS5 запущен, чужой пароль не принимается."
            if curl -s -o /dev/null --max-time 15 -x "$PROXY_LOCAL" https://www.google.com; then
                success "Через прокси открывается интернет."
            else
                warn "Через прокси не открылся google.com — проверь выход в интернет у этого сервера."
            fi
            SOCKS_NODE_STATUS=""
            if [[ -n "$SOCKS_NODE_ADDR" ]]; then
                if node_tcp_ok "$SOCKS_NODE_ADDR"; then
                    SOCKS_NODE_STATUS="доступна"
                    success "С этого сервера нода $SOCKS_NODE_ADDR доступна — прокси подходит."
                else
                    SOCKS_NODE_STATUS="НЕ доступна"
                    warn "С этого сервера нода $SOCKS_NODE_ADDR НЕ доступна — такой прокси не поможет."
                    warn "Поставь SOCKS5 на другой сервер, с которого нода открывается."
                fi
            fi
            SOCKS_URL="socks5://${SOCKS_USER}:${SOCKS_PASS}@${SERVER_IP:-<IP_этого_сервера>}:${SOCKS_PORT}"
            {
            echo "===== SOCKS5 для панели — $(date '+%F %T') ====="
            echo "Прокси URL : ${SOCKS_URL}"
            echo "Доступ     : ${PANEL_IP:-все (по паролю)}${PANEL_HOST:+ = $PANEL_HOST}"
            if [[ -n "$SOCKS_NODE_ADDR" ]]; then echo "Нода       : $SOCKS_NODE_ADDR — $SOCKS_NODE_STATUS"; fi
            } > /root/socks5-proxy.txt
            chmod 600 /root/socks5-proxy.txt
        fi
    fi
fi


# ============================================================
#  10. CONFIG PROFILE ДЛЯ ПАНЕЛИ
# ============================================================
head_ "Config Profile для панели"

b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
if [[ $USE_REALITY == y ]]; then
    # Ключи Reality генерируем один раз и сохраняем — при повторном запуске профиль не меняется
    KEYS_FILE="$NODE_DIR/.reality_keys"
    if [[ -f "$KEYS_FILE" ]]; then
        # shellcheck disable=SC1090
        source "$KEYS_FILE"
    else
        KEY_TMP="$(mktemp)"
        openssl genpkey -algorithm X25519 -out "$KEY_TMP" 2>/dev/null
        REALITY_PRIVATE="$(openssl pkey -in "$KEY_TMP" -outform DER | tail -c 32 | b64url)"
        REALITY_PUBLIC="$(openssl pkey -in "$KEY_TMP" -pubout -outform DER | tail -c 32 | b64url)"
        rm -f "$KEY_TMP"
        SHORT_ID="$(openssl rand -hex 8)"
        XHTTP_PATH="/$(openssl rand -hex 6)"
        GRPC_SERVICE="$(openssl rand -hex 6)"
        printf 'REALITY_PRIVATE=%q\nREALITY_PUBLIC=%q\nSHORT_ID=%q\nXHTTP_PATH=%q\nGRPC_SERVICE=%q\n' \
            "$REALITY_PRIVATE" "$REALITY_PUBLIC" "$SHORT_ID" "$XHTTP_PATH" "$GRPC_SERVICE" > "$KEYS_FILE"
        chmod 600 "$KEYS_FILE"
    fi
    [[ ${#REALITY_PRIVATE} -eq 43 ]] || die "Не удалось сгенерировать ключи Reality." "Проверь: openssl version (нужен 1.1.1+)"
fi

reality_stream() { # reality_stream <network> <extra-json>
    cat <<JSON
{
  "network": "$1", $2
  "security": "reality",
  "realitySettings": {
    "show": false, "xver": 0,
    "target": "${REALITY_TARGET}",
    "serverNames": ["${REALITY_SNI}"],
    "privateKey": "${REALITY_PRIVATE}",
    "shortIds": ["", "${SHORT_ID}"]
  }
}
JSON
}
vless_inbound() { # vless_inbound <tag> <port> <stream-json>
    cat <<JSON
{
  "tag": "$1", "port": $2, "listen": "${XRAY_LISTEN}", "protocol": "vless",
  "settings": { "clients": [], "decryption": "none" },
  "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] },
  "streamSettings": $3
}
JSON
}

XRAY_LISTEN="0.0.0.0"
if [[ $IPV6_ONLY == y ]]; then XRAY_LISTEN="::"; fi

# ── WARP: выход в IPv4 с сервера без IPv4 ────────────────────
# Xray сам поднимает WireGuard-туннель к Cloudflare по IPv6 (без модулей ядра — работает в LXC).
WARP_FILE="$NODE_DIR/.warp"
WARP_ENDPOINT="[2606:4700:d0::a29f:c001]:2408"
warp_register() {
    local key priv pub resp
    key="$(mktemp)"
    openssl genpkey -algorithm X25519 -out "$key" 2>/dev/null
    priv="$(openssl pkey -in "$key" -outform DER | tail -c 32 | base64 -w0)"
    pub="$(openssl pkey -in "$key" -pubout -outform DER | tail -c 32 | base64 -w0)"
    rm -f "$key"
    resp="$(curl -fsS --max-time 20 -X POST https://api.cloudflareclient.com/v0a2158/reg \
        -H 'User-Agent: okhttp/3.12.1' -H 'CF-Client-Version: a-6.10-2158' -H 'Content-Type: application/json' \
        -d "{\"key\":\"$pub\",\"install_id\":\"\",\"fcm_token\":\"\",\"tos\":\"$(date -u +%FT%T.000Z)\",\"type\":\"Android\",\"model\":\"PC\",\"locale\":\"en_US\"}" \
        2>>"$INSTALL_LOG")" || return 1
    warp_save "$priv" "$resp"
}
warp_save() { # warp_save <приватный ключ> <ответ API>
    local v4 peer cid reserved
    v4="$(jq -r '(.result // .).config.interface.addresses.v4 // empty' <<<"$2" 2>/dev/null)" || return 1
    peer="$(jq -r '(.result // .).config.peers[0].public_key // empty' <<<"$2")" || return 1
    cid="$(jq -r '(.result // .).config.client_id // empty' <<<"$2")" || return 1
    [[ -n "$v4" && -n "$peer" && -n "$cid" ]] || return 1
    reserved="$(base64 -d <<<"$cid" | od -An -tu1 | xargs | tr ' ' ',')"
    printf 'WARP_PRIVATE=%q\nWARP_V4=%q\nWARP_PEER=%q\nWARP_RESERVED=%q\n' "$1" "$v4" "$peer" "$reserved" > "$WARP_FILE"
    chmod 600 "$WARP_FILE"
}
warp_outbound() {
    cat <<JSON
{ "tag": "WARP", "protocol": "wireguard", "targetStrategy": "ForceIPv4", "settings": {
    "secretKey": "${WARP_PRIVATE}", "address": ["${WARP_V4%/*}/32"], "noKernelTun": true, "mtu": 1280,
    "reserved": [${WARP_RESERVED}],
    "peers": [{ "publicKey": "${WARP_PEER}", "endpoint": "${WARP_ENDPOINT}", "allowedIPs": ["0.0.0.0/0"], "keepAlive": 25 }] } }
JSON
}
# Проверка туннеля ядром Xray из контейнера ноды
warp_works() {
    local bin port=$((30000 + RANDOM % 20000)) out
    bin="$(docker exec remnanode sh -c 'command -v rw-core || command -v xray' 2>/dev/null)" || return 1
    printf '{"log":{"loglevel":"warning"},"inbounds":[{"listen":"127.0.0.1","port":%s,"protocol":"socks","settings":{"auth":"noauth"}}],"outbounds":[%s]}' \
        "$port" "$(warp_outbound)" | docker exec -i remnanode timeout 25 "$bin" run -c stdin: >>"$INSTALL_LOG" 2>&1 &
    sleep 5
    out="$(curl -s --max-time 15 -x "socks5://127.0.0.1:$port" https://1.1.1.1/cdn-cgi/trace || true)"
    grep -q '^warp=\(on\|plus\)' <<<"$out"
}
WARP_OK=n
if [[ $IPV6_ONLY == y && $USE_WARP == y ]]; then
    if [[ -f "$WARP_FILE" ]] || retry 3 warp_register; then
        # shellcheck disable=SC1090
        source "$WARP_FILE"
        WARP_OK=y
        if warp_works; then success "WARP работает — сайты без IPv6 будут открываться."
        else warn "WARP зарегистрирован, но проверка туннеля не прошла. Если сайты без IPv6 не откроются — запусти скрипт ещё раз, удалив $WARP_FILE"; fi
    else
        warn "Не удалось зарегистрировать WARP — через ноду откроются только сайты с IPv6. Повтори запуск позже."
    fi
fi

INBOUNDS=()
if [[ $USE_TCP == y ]]; then
    INBOUNDS+=("$(vless_inbound "${NODE_TAG}_TCP" "$TCP_PORT" "$(reality_stream tcp '')")")
fi
if [[ $USE_XHTTP == y ]]; then
    INBOUNDS+=("$(vless_inbound "${NODE_TAG}_XHTTP" "$XHTTP_PORT" \
        "$(reality_stream xhttp "\"xhttpSettings\": { \"path\": \"${XHTTP_PATH}\", \"mode\": \"auto\" },")")")
fi
if [[ $USE_GRPC == y ]]; then
    INBOUNDS+=("$(vless_inbound "${NODE_TAG}_GRPC" "$GRPC_PORT" \
        "$(reality_stream grpc "\"grpcSettings\": { \"serviceName\": \"${GRPC_SERVICE}\" },")")")
fi
if [[ $USE_BRIDGE == y ]]; then
    INBOUNDS+=("$(vless_inbound "${NODE_TAG}_BRIDGE" "$BRIDGE_PORT" \
        "$(reality_stream xhttp "\"xhttpSettings\": { \"path\": \"${XHTTP_PATH}\", \"mode\": \"auto\" },")")")
fi
if [[ $USE_HY2 == y ]]; then
    INBOUNDS+=("$(cat <<JSON
{
  "tag": "${NODE_TAG}_HY2", "port": ${HY2_PORT}, "listen": "${XRAY_LISTEN}", "protocol": "hysteria",
  "settings": { "clients": [], "version": 2 },
  "streamSettings": {
    "network": "hysteria",
    "security": "tls",
    "finalmask": { "quicParams": { "debug": false, "congestion": "bbr" } },
    "tlsSettings": {
      "alpn": ["h3"],
      "certificates": [{
        "keyFile": "/etc/letsencrypt/live/${HY2_DOMAIN}/privkey.pem",
        "certificateFile": "/etc/letsencrypt/live/${HY2_DOMAIN}/fullchain.pem"
      }]
    },
    "hysteriaSettings": { "version": 2 }
  }
}
JSON
)")
fi

INBOUNDS_JSON="$(IFS=,; echo "${INBOUNDS[*]}")"
DIRECT_JSON='{ "tag": "DIRECT", "protocol": "freedom" }'
ROUTE_HEAD=""; ROUTE_TAIL=""; EXTRA_OUT=""
if [[ $IPV6_ONLY == y ]]; then
    DIRECT_JSON='{ "tag": "DIRECT", "protocol": "freedom", "streamSettings": { "sockopt": { "domainStrategy": "UseIPv6" } } }'
fi
if [[ $WARP_OK == y ]]; then
    # Есть IPv6 у сайта — напрямую, иначе через WARP. IPOnDemand нужен, чтобы домен проверялся по IP.
    EXTRA_OUT=", $(warp_outbound)"
    ROUTE_HEAD='"domainStrategy": "IPOnDemand",'
    ROUTE_TAIL=', { "ip": ["::/0"], "outboundTag": "DIRECT" }, { "network": "tcp,udp", "outboundTag": "WARP" }'
fi
PROFILE_RAW=$(cat <<JSON
{
  "log": { "loglevel": "none" },
  "inbounds": [ ${INBOUNDS_JSON} ],
  "outbounds": [
    ${DIRECT_JSON},
    { "tag": "BLOCK", "protocol": "blackhole" }${EXTRA_OUT}
  ],
  "routing": { ${ROUTE_HEAD}
    "rules": [
      { "ip": ["geoip:private"], "outboundTag": "BLOCK" },
      { "domain": ["geosite:private"], "outboundTag": "BLOCK" },
      { "protocol": ["bittorrent"], "outboundTag": "BLOCK" }${ROUTE_TAIL}
    ]
  }
}
JSON
)
if ! printf '%s\n' "$PROFILE_RAW" | jq . > "$NODE_DIR/profile.json"; then
    printf '%s\n' "$PROFILE_RAW" > "$NODE_DIR/profile.json"
    die "Профиль для панели получился некорректным JSON." "Пришли файл $NODE_DIR/profile.json — это ошибка скрипта."
fi
chmod 600 "$NODE_DIR/profile.json"
success "Профиль сохранён: $NODE_DIR/profile.json (inbound'ов: ${#INBOUNDS[@]})"

# Куски для профиля RU-ноды: выход на эту ноду и проброс порта для панели
BRIDGE_FILE="$NODE_DIR/ru-bridge.txt"
if [[ -n "$RU_ADDR" ]]; then
    # RU-сервер задан по IPv6 — каскад идёт по IPv6, иначе по IPv4
    if [[ "$RU_ADDR" == *:* ]]; then CASCADE_IP="$SERVER_IP6"; else CASCADE_IP="$SERVER_IP"; fi
    RU_API_TAG="${NODE_TAG}_API"
    {
    echo "Между соседними элементами списков в JSON должна стоять запятая."; echo
    echo "1) В \"inbounds\" — порт, через который панель управляет нодой $NODE_TAG:"
    jq -n --arg t "$RU_API_TAG" --arg a "$CASCADE_IP" --argjson l "$RU_API_PORT" --argjson p "$NODE_PORT" \
        '{tag:$t,port:$l,listen:"0.0.0.0",protocol:"dokodemo-door",settings:{address:$a,port:$p,network:"tcp"}}'
    if [[ $USE_BRIDGE == y ]]; then
        echo; echo "2) В \"outbounds\" — выход на ноду $NODE_TAG (id — VLESS UUID служебного пользователя):"
        jq -n --arg t "TO_$NODE_TAG" --arg a "$CASCADE_IP" --argjson p "$BRIDGE_PORT" --arg path "$XHTTP_PATH" \
            --arg sni "$REALITY_SNI" --arg k "$REALITY_PUBLIC" --arg sid "$SHORT_ID" \
            '{tag:$t,protocol:"vless",settings:{address:$a,port:$p,id:"ВСТАВЬ_VLESS_UUID",encryption:"none"},
              streamSettings:{network:"xhttp",security:"reality",xhttpSettings:{path:$path,mode:"auto"},
              realitySettings:{serverName:$sni,fingerprint:"chrome",password:$k,publicKey:$k,shortId:$sid}}}'
    fi
    echo; echo "3) В \"rules\" — в самое НАЧАЛО списка:"
    if [[ -n "$PANEL_IP" ]]; then
        jq -nc --arg t "$RU_API_TAG" --arg p "$PANEL_IP" '{inboundTag:[$t],source:[$p],outboundTag:"DIRECT"}, {inboundTag:[$t],outboundTag:"BLOCK"}'
    else
        jq -nc --arg t "$RU_API_TAG" '{inboundTag:[$t],outboundTag:"DIRECT"}'
    fi
    if [[ $USE_BRIDGE == y ]]; then
        echo; echo "4) В \"rules\" — в самый КОНЕЦ (вместо метки поставь tag своего inbound'а RU-ноды):"
        jq -nc --arg o "TO_$NODE_TAG" '{inboundTag:["TAG_INBOUND_RU_НОДЫ"],outboundTag:$o}'
    fi
    echo; echo "5) На RU-сервере открыть порт:"
    echo "sudo ufw allow ${PANEL_IP:+from $PANEL_IP to any port }${RU_API_PORT}$( [[ -n "$PANEL_IP" ]] && echo ' proto tcp' || echo '/tcp' )"
    } > "$BRIDGE_FILE"
    chmod 600 "$BRIDGE_FILE"
    success "Куски для профиля RU-ноды: $BRIDGE_FILE"
fi

# ============================================================
#  11. SSH: НОВЫЙ ПОРТ, ТОЛЬКО КЛЮЧИ
# ============================================================
head_ "SSH"

SSHD_CONFIG="/etc/ssh/sshd_config"
TEMP_OLD="/etc/ssh/sshd_config.d/99-temp-old-port.conf"
cp "$SSHD_CONFIG" "${SSHD_CONFIG}.bak.$(date +%s)"
mkdir -p /etc/ssh/sshd_config.d

# Порт прописываем прямо в /etc/ssh/sshd_config: "#Port 22" → "Port ${SSH_PORT}".
# Все прочие активные Port (в основном конфиге и drop-in файлах) комментируем.
sed -i -E 's/^[[:space:]]*Port[[:space:]]+/#&/' "$SSHD_CONFIG"
sed -i -E 's/^[[:space:]]*Port[[:space:]]+/#&/' /etc/ssh/sshd_config.d/*.conf 2>/dev/null || true
if grep -qE '^#[[:space:]]*Port[[:space:]]+' "$SSHD_CONFIG"; then
    sed -i -E "0,/^#[[:space:]]*Port[[:space:]]+.*/s//Port ${SSH_PORT}/" "$SSHD_CONFIG"
else
    echo "Port ${SSH_PORT}" >> "$SSHD_CONFIG"
fi
if ! grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_CONFIG"; then
    sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' "$SSHD_CONFIG"
fi
# Остальные параметры — в 00- (грузится первым и имеет приоритет над 50-cloud-init.conf)
cat > /etc/ssh/sshd_config.d/00-node-setup.conf <<EOF
PermitRootLogin prohibit-password
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF

# Страховка: пока ты не подтвердил вход по новому порту, sshd слушает и старый.
OLD_PORTS=""
for p in $CURRENT_SSH_PORTS; do
    if [[ "$p" != "$SSH_PORT" ]]; then OLD_PORTS+="$p "; fi
done
if [[ -n "$OLD_PORTS" ]]; then
    : > "$TEMP_OLD"
    for p in $OLD_PORTS; do echo "Port $p" >> "$TEMP_OLD"; done
fi

# Папка /run/sshd исчезает, когда служба ssh останавливается (например, при обновлении пакетов),
# а без неё sshd -t считает ошибочным любой конфиг
sshd_test() { mkdir -p /run/sshd; chmod 755 /run/sshd; sshd -t; }
SSHD_ERR="$(sshd_test 2>&1)" || SSHD_BAD=y
if [[ "${SSHD_BAD:-n}" == y ]]; then
    echo "$SSHD_ERR"
    rm -f "$TEMP_OLD" /etc/ssh/sshd_config.d/00-node-setup.conf
    cp "$(ls -t "${SSHD_CONFIG}".bak.* | head -n1)" "$SSHD_CONFIG"
    die "Новый конфиг sshd не прошёл проверку — откатил изменения, SSH работает как раньше." \
        "Причина — в строках выше. Пришли их вместе с выводом: sshd -t"
fi

# Служба SSH: в Ubuntu/Debian — ssh, в RHEL-подобных — sshd
if unit_loaded ssh.service; then SSH_UNIT=ssh
elif unit_loaded sshd.service; then SSH_UNIT=sshd
else SSH_UNIT=""
fi
SSH_SOCKET=n
if systemctl is-enabled --quiet ssh.socket 2>/dev/null; then SSH_SOCKET=y; fi
if [[ -z "$SSH_UNIT" && $SSH_SOCKET == n ]]; then
    die "Не найдена служба SSH (ни ssh.service, ни sshd.service)." "Пришли вывод: systemctl list-unit-files | grep -i ssh"
fi

# Перезапуск sshd НЕ рвёт открытые сессии (KillMode=process) — меняется только приём новых подключений.
restart_sshd() {
    systemctl daemon-reload
    # Ubuntu 22.10+: socket activation — порты берутся из ssh.socket (генерируется из sshd_config)
    if [[ $SSH_SOCKET == y ]]; then
        systemctl restart ssh.socket || warn "Не удалось перезапустить ssh.socket"
    fi
    if [[ -n "$SSH_UNIT" ]]; then
        systemctl restart "$SSH_UNIT" || warn "Не удалось перезапустить $SSH_UNIT (проверю, слушает ли порт)"
    fi
    sleep 2
}
restart_sshd

# Вход root отключаем полностью, только когда доказано, что новый пользователь входит сам
disable_root_login() {
    printf 'PermitRootLogin no\nPasswordAuthentication no\n' > /etc/ssh/sshd_config.d/00-disable-root.conf
    if sshd_test; then
        restart_sshd; success "Вход root по SSH отключён. Только «$NEW_USER» и только по ключу."
    else
        rm -f /etc/ssh/sshd_config.d/00-disable-root.conf; warn "Не удалось отключить вход root — проверь: sshd -t"
    fi
}

SSH_CLOSED_OLD=n
if ! wait_until 15 tcp_listen "$SSH_PORT"; then
    warn "SSH НЕ слушает порт $SSH_PORT! Старый порт (${OLD_PORTS:-22}) оставлен — доступ не потерян."
    warn "Проверь: ss -tlnp | grep ssh ; journalctl -u ${SSH_UNIT:-ssh} --no-pager | tail -20"
elif [[ -z "$OLD_PORTS" ]]; then
    SSH_CLOSED_OLD=y
    success "SSH слушает порт $SSH_PORT."
    # Скрипт запущен через sudo из-под нового пользователя — значит, его вход уже работает
    if [[ "${SUDO_USER:-}" == "$NEW_USER" ]]; then disable_root_login; fi
else
    success "SSH слушает порты: $SSH_PORT (новый) и ${OLD_PORTS% } (временно, для страховки)."
    ANS=""
    if { : </dev/tty; } 2>/dev/null; then
        echo
        echo -e "${BOLD}${YELLOW}Последний шаг. Открой НОВОЕ окно терминала (это не закрывай!) и проверь вход:${RESET}"
        echo -e "    ${BOLD}ssh -p ${SSH_PORT} ${NEW_USER}@${SERVER_ADDR:-<IP>}${RESET}"
        echo -e "Если не ответить за 10 минут — старый порт останется открытым (безопасный вариант)."
        read -r -t 600 -p "Вход по порту ${SSH_PORT} работает? Закрыть старый порт ${OLD_PORTS% }? [y/N]: " ANS </dev/tty || true
        echo
    fi
    if [[ "${ANS,,}" =~ ^(y|yes|д|да)$ ]]; then
        rm -f "$TEMP_OLD"
        disable_root_login
        restart_sshd
        for p in $OLD_PORTS; do ufw delete allow "${p}/tcp" >/dev/null 2>&1 || true; done
        ufw delete allow OpenSSH >/dev/null 2>&1 || true
        SSH_CLOSED_OLD=y
        success "Старый порт закрыт. SSH только на ${SSH_PORT}."
    else
        warn "Старый порт ${OLD_PORTS% } оставлен открытым. Когда проверишь вход по ${SSH_PORT}, закрой его:"
        RESTART_HINT="sudo systemctl daemon-reload"
        if [[ $SSH_SOCKET == y ]]; then RESTART_HINT+=" && sudo systemctl restart ssh.socket"; fi
        if [[ -n "$SSH_UNIT" ]]; then RESTART_HINT+=" && sudo systemctl restart $SSH_UNIT"; fi
        echo "    sudo rm -f $TEMP_OLD && $RESTART_HINT"
        for p in $OLD_PORTS; do echo "    sudo ufw delete allow ${p}/tcp"; done
        echo "    printf 'PermitRootLogin no\\nPasswordAuthentication no\\n' | sudo tee /etc/ssh/sshd_config.d/00-disable-root.conf   # вход root"
    fi
fi

# ============================================================
#  11b. FAIL2BAN — блокировка тех, кто подбирает вход по SSH
# ============================================================
head_ "Защита от перебора (fail2ban)"
F2B_OK=n
if ( export DEBIAN_FRONTEND=noninteractive; apt-get install "${APT_OPTS[@]}" fail2ban python3-systemd ) >>"$INSTALL_LOG" 2>&1; then
    mkdir -p /etc/fail2ban/jail.d /etc/fail2ban/fail2ban.d
    # Блокируем через UFW (сразу на всех портах); если UFW не работает — способом по умолчанию
    F2B_ACTION=""
    if [[ $UFW_OK == y ]]; then F2B_ACTION="banaction = ufw"; fi
    # Панель, RU-сервер и сам сервер не блокируются никогда.
    # mode = aggressive: обычный режим не видит попыток на сервере, где вход только по ключу.
    cat > /etc/fail2ban/jail.d/zz-node-setup.local <<EOF
[sshd]
enabled = true
mode = aggressive
backend = systemd
port = ${SSH_PORT}
${F2B_ACTION}
ignoreip = 127.0.0.1/8 ::1 ${PANEL_IP} ${PANEL_IP6} ${RU_ADDR}
findtime = 10m
maxretry = 5
bantime = 1h
bantime.increment = true
bantime.maxtime = 1w
EOF
    printf '[DEFAULT]\ndbpurgeage = 8d\n' > /etc/fail2ban/fail2ban.d/zz-node-setup.local
    systemctl enable fail2ban >/dev/null 2>&1 || true
    systemctl restart fail2ban >>"$INSTALL_LOG" 2>&1 || true
    if wait_until 15 fail2ban-client status sshd; then
        F2B_OK=y
        success "fail2ban работает: 5 неудачных попыток за 10 минут — блокировка на час, повторно — дольше (до недели)."
    else
        warn "fail2ban не запустился — нода от этого не зависит. Причина: journalctl -u fail2ban --no-pager | tail -20"
    fi
else
    warn "Не удалось установить fail2ban — нода от этого не зависит. Повтори запуск скрипта позже."
fi

# ============================================================
#  12. ИТОГОВАЯ ПРОВЕРКА
# ============================================================
head_ "Итоговая проверка"

CHECK_FAILS=0
check() { # check <что проверяем> <как исправить> <команда...>
    local name=$1 fix=$2; shift 2
    if "$@" >/dev/null 2>&1; then
        echo -e "  ${GREEN}✔${RESET} $name"
    else
        echo -e "  ${RED}✘${RESET} $name"
        echo -e "      ${YELLOW}→${RESET} $fix"
        CHECK_FAILS=$((CHECK_FAILS + 1))
    fi
}

check "Docker работает" "systemctl restart docker" docker info
check "remnanode запущен" "docker compose -f $NODE_DIR/docker-compose.yml logs --tail 30" node_ready
check "Нода слушает Node Port $NODE_PORT" "docker logs --tail 30 remnanode (часто — неверный SECRET_KEY)" tcp_listen "$NODE_PORT"
if [[ $USE_HY2 == y ]]; then
    check "Сертификат Hysteria2 есть" "запусти скрипт ещё раз" test -f "$CERTBOT_DIR/certs/live/$HY2_DOMAIN/fullchain.pem"
    check "Сертификат виден внутри ноды" "docker compose -f $NODE_DIR/docker-compose.yml up -d --force-recreate" \
        docker exec remnanode test -f "/etc/letsencrypt/live/$HY2_DOMAIN/fullchain.pem"
    check "Cron автопродления установлен" "запусти скрипт ещё раз" cron_has "$CERTBOT_DIR/renew.sh"
fi
if [[ $USE_BRIDGE == y && -n "$RU_ADDR" ]]; then
    check "RU-сервер $RU_ADDR отвечает на ping (✘ не страшно, если ping там закрыт)" "проверь адрес: на RU-сервере ip -6 addr" ping -c 2 -W 3 "$RU_ADDR"
fi
if [[ $SELFSTEAL == y ]]; then
    check "Caddy (Selfsteal) запущен" "docker logs --tail 30 selfsteal-caddy" \
        bash -c "[[ \$(docker inspect -f '{{.State.Running}}' selfsteal-caddy) == true ]]"
    check "Сертификат Selfsteal получен" "${REC}-запись $SELFSTEAL_DOMAIN → ${SERVER_ADDR:-IP}; через пару минут: docker logs selfsteal-caddy" caddy_cert_ready
    check "Сайт отвечает на 127.0.0.1:$SELFSTEAL_PORT" "docker logs --tail 30 selfsteal-caddy" caddy_https_ok
fi
check "Профиль для панели создан" "запусти скрипт ещё раз" jq -e '.inbounds | length > 0' "$NODE_DIR/profile.json"
if [[ $SOCKS5 == y ]]; then
    check "SOCKS5 для панели работает" "docker logs --tail 30 socks5-proxy" \
        bash -c "[[ \$(docker inspect -f '{{.State.Running}}' socks5-proxy) == true ]]"
fi
if [[ $UFW_OK == y ]]; then
    check "UFW включён" "ufw --force enable" ufw_active
fi
if [[ $F2B_OK == y ]]; then check "fail2ban защищает SSH" "journalctl -u fail2ban | tail" fail2ban-client status sshd; fi
check "SSH слушает порт $SSH_PORT" "ss -tlnp | grep ssh ; journalctl -u ${SSH_UNIT:-ssh} | tail" tcp_listen "$SSH_PORT"

# ============================================================
#  13. ИТОГ
# ============================================================
{
echo "===== Remnawave node setup — $(date '+%F %T') ====="
echo "IP сервера      : ${SERVER_ADDR:-?}"
echo "SSH             : ssh -p ${SSH_PORT} ${NEW_USER}@${SERVER_ADDR:-<IP>}"
if [[ $SSH_CLOSED_OLD == n && -n "$OLD_PORTS" ]]; then echo "                  (старый порт ${OLD_PORTS% } пока тоже открыт)"; fi
echo "Node Port       : ${NODE_PORT}${PANEL_IP:+ (открыт только для ${PANEL_IP}${PANEL_HOST:+ = ${PANEL_HOST}})}"
if [[ -n "$PANEL_HOST" ]]; then
    echo "                  если IP панели сменится: sudo ufw allow from <новый IP> to any port ${NODE_PORT} proto tcp"
fi
if [[ $USE_TCP   == y ]]; then echo "VLESS TCP       : ${TCP_PORT}/tcp"; fi
if [[ $USE_XHTTP == y ]]; then echo "VLESS XHTTP     : ${XHTTP_PORT}/tcp, path ${XHTTP_PATH}"; fi
if [[ $USE_GRPC  == y ]]; then echo "VLESS gRPC      : ${GRPC_PORT}/tcp, serviceName ${GRPC_SERVICE}"; fi
if [[ $USE_HY2   == y ]]; then echo "Hysteria2       : ${HY2_PORT}/udp, домен ${HY2_DOMAIN}"; fi
if [[ $USE_REALITY == y ]]; then
    echo "Reality SNI     : ${REALITY_SNI}"
    echo "Reality target  : ${REALITY_TARGET}"
    echo "Reality private : ${REALITY_PRIVATE}"
    echo "Reality public  : ${REALITY_PUBLIC}"
    echo "Reality shortId : ${SHORT_ID}"
fi
if [[ $SELFSTEAL == y ]]; then echo "Selfsteal       : ${SELFSTEAL_DOMAIN} → 127.0.0.1:${SELFSTEAL_PORT} (${CADDY_DIR})"; fi
if [[ $USE_BRIDGE == y ]]; then echo "Мост            : ${BRIDGE_PORT}/tcp${RU_ADDR:+ (открыт только для $RU_ADDR)}"; fi
if [[ -n "$RU_ADDR" ]]; then echo "Для RU-ноды     : sudo cat ${BRIDGE_FILE}"; fi
if [[ $IPV6_ONLY == y ]]; then echo "WARP (IPv4)     : $(yn $WARP_OK)"; fi
echo "Нода            : ${NODE_DIR}/docker-compose.yml"
echo "Профиль панели  : ${NODE_DIR}/profile.json"
if [[ $SOCKS_OK == y && -f /root/socks5-proxy.txt ]]; then
    echo "SOCKS5 (Прокси URL для другой ноды в панели):"
    grep -E '^Прокси URL' /root/socks5-proxy.txt | sed 's/^Прокси URL *: */    /' || true
fi
} > "$SUMMARY_FILE"
chmod 600 "$SUMMARY_FILE"

head_ "ГОТОВО"
cat "$SUMMARY_FILE"
echo
echo -e "${BOLD}Config Profile — скопируй целиком в панель (Config Profiles → +):${RESET}"
echo "────────────────────────────────────────────────────────────"
cat "$NODE_DIR/profile.json"
echo "────────────────────────────────────────────────────────────"
echo
echo -e "${BOLD}В панели осталось:${RESET}"
echo "  1. Config Profiles → создать профиль и вставить JSON выше (или: sudo cat ${NODE_DIR}/profile.json)."
echo "     Файл читается только через sudo — в нём приватный ключ Reality."
echo "  2. Nodes → у этой ноды выбрать профиль и отметить inbound'ы."
if [[ $BRIDGE_ONLY == n ]]; then echo "  3. Hosts → создать хост для каждого inbound'а."
else echo "  3. Hosts для этой ноды не нужны: клиенты подключаются к RU-ноде."; fi
if [[ -n "$RU_ADDR" ]]; then
    echo -e "  ${BOLD}Адрес ноды в панели:${RESET} Address = IPv4 или домен RU-сервера, Node Port = $RU_API_PORT"
    echo "     (две ноды не могут иметь одинаковый Address: если он занят, создай ещё один домен с A-записью на RU-сервер)"
fi
if [[ $USE_BRIDGE == y ]]; then
    echo "  4. Internal Squads → новый сквад только с inbound'ом ${NODE_TAG}_BRIDGE."
    echo "  5. Users → служебный пользователь: без лимита, срок до 2099, только этот сквад. Скопируй его VLESS UUID."
fi
if [[ -n "$RU_ADDR" ]]; then
    echo; echo -e "${BOLD}Добавь в профиль RU-ноды:${RESET}"
    echo "────────────────────────────────────────────────────────────"
    cat "$BRIDGE_FILE"
    echo "────────────────────────────────────────────────────────────"
fi
if [[ $SELFSTEAL == y ]]; then
    echo "  После шага 2 нода запустит Xray на порту 443, и тогда https://${SELFSTEAL_DOMAIN} откроется в браузере."
    if [[ $IPV6_ONLY == y ]]; then echo "  (только с устройства, у которого есть IPv6)"; fi
    echo "  Проверка: curl -sI https://${SELFSTEAL_DOMAIN} | head -1   → HTTP/2 200"
fi
echo
if (( CHECK_FAILS > 0 )); then
    warn "Проверок не пройдено: $CHECK_FAILS — исправь по подсказкам «→» выше и запусти скрипт ещё раз."
else
    success "Все проверки пройдены."
fi
echo "Итог: sudo cat ${SUMMARY_FILE}   Полный лог: sudo tail -100 ${INSTALL_LOG}"
sleep 1

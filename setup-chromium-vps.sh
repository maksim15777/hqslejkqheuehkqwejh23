#!/usr/bin/env bash
#
# setup-chromium-vps.sh
# ----------------------------------------------------------
# Установка Google Chromium на VPS для запуска прямо из консоли.
# Поддерживаемые дистрибутивы:
#   Debian/Ubuntu, CentOS/RHEL/Rocky/Alma, Fedora, Alpine, Arch/Manjaro
#
# Что делает:
#   1. Ставит chromium (или chromium-browser / google-chrome).
#   2. Ставит Xvfb (виртуальный фреймбуфер) — браузер работает без монитора.
#   3. Ставит шрифты и X11/графические библиотеки, чтобы страницы рендерились.
#   4. Поднимает системную и сессионную dbus-шину (иначе Chromium спамит
#      ошибками "Failed to connect to the bus").
#   5. Создаёт команду-обёртку `chromium-console`, которая запускает браузер
#      на виртуальном дисплее с нужными флагами для сервера.
#   6. Ставит noVNC + x11vnc + websockify и команду `chromium-vnc` для
#      удалённого доступа к окну браузера через веб (http://VPS:6080/vnc.html).
#
# Использование:
#   sudo bash setup-chromium-vps.sh
#
# После установки:
#   chromium-console --headless --dump-dom https://example.com   # headless
#   chromium-console https://example.com        # на виртуальном дисплее (без GUI-доступа)
#   chromium-vnc https://example.com            # веб-доступ к окну через noVNC
# ----------------------------------------------------------
set -euo pipefail

# ---------------------- Цвета ----------------------
# Используем ANSI-C quoting $'...', чтобы переменные содержали реальные
# ESC-байты (работают и в форматной строке printf, и в аргументах %s).
if [ -t 1 ]; then
    C_G=$'\033[0;32m'; C_R=$'\033[0;31m'; C_Y=$'\033[1;33m'; C_C=$'\033[0;36m'; C_N=$'\033[0m'
else
    C_G=''; C_R=''; C_Y=''; C_C=''; C_N=''
fi

log()  { printf "${C_G}[+]${C_N} %s\n" "$*"; }
warn() { printf "${C_Y}[!]${C_N} %s\n" "$*"; }
err()  { printf "${C_R}[x]${C_N} %s\n" "$*" >&2; }
die()  { err "$*"; exit 1; }

# ---------------------- Проверка root ----------------------
[ "$(id -u)" -eq 0 ] || die "Запустите от root: sudo bash $0"

# ---------------------- Определение ОС ----------------------
if [ -f /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    DISTRO="${ID:-}"
    DISTRO_FAMILY="${ID_LIKE:-}"
else
    die "Не удалось определить дистрибутив (нет /etc/os-release)"
fi

# Нормализация семейства
family_of() {
    case "$1" in
        debian|ubuntu|linuxmint|pop) echo "debian" ;;
        centos|rhel|rocky|almalinux|ol) echo "rhel" ;;
        fedora) echo "fedora" ;;
        alpine) echo "alpine" ;;
        arch|manjaro|garuda) echo "arch" ;;
        *) echo "$1" ;;
    esac
}
FAMILY="$(family_of "$DISTRO")"

log "Дистрибутив: ${C_C}${DISTRO}${C_N} (семейство: ${C_C}${FAMILY}${C_N})"

# ---------------------- Установка пакетов ----------------------
install_pkgs() {
    log "Обновление индексов пакетов..."
    case "$FAMILY" in
        debian)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y
            apt-get install -y --no-install-recommends \
                chromium chromium-driver \
                xvfb xauth \
                fonts-liberation fonts-dejavu-core fonts-noto-color-emoji \
                libnss3 libatk1.0-0 libatk-bridge2.0-0 libcups2 libdrm2 \
                libxkbcommon0 libxcomposite1 libxdamage1 libxfixes3 \
                libxrandr2 libgbm1 libasound2 libpango-1.0-0 \
                libcairo2 dbus-x11 ca-certificates \
                x11vnc python3 python3-pip curl
            ;;
        rhel)
            if command -v dnf >/dev/null 2>&1; then PM=dnf; else PM=yum; fi
            $PM install -y epel-release 2>/dev/null || true
            $PM install -y \
                chromium chromium-headless \
                xorg-x11-server-Xvfb xorg-x11-xauth \
                liberation-fonts dejavu-sans-fonts google-noto-emoji-fonts \
                nss atk cups-libs libdrm libxkbcommon libXcomposite libXdamage \
                libXfixes libXrandr mesa-libgbm alsa-lib pango cairo \
                dbus-x11 ca-certificates \
                x11vnc python3 python3-pip curl
            ;;
        fedora)
            dnf install -y \
                chromium \
                xorg-x11-server-Xvfb xorg-x11-xauth \
                liberation-fonts dejavu-sans-fonts google-noto-emoji-fonts \
                nss atk cups-libs libdrm libxkbcommon libXcomposite libXdamage \
                libXfixes libXrandr mesa-libgbm alsa-lib pango cairo \
                dbus-x11 ca-certificates \
                x11vnc python3 python3-pip curl
            ;;
        alpine)
            apk update
            apk add --no-cache \
                chromium chromium-chromedriver \
                xvfb \
                font-noto font-dejavu font-liberation \
                nss freetype harfbuzz ttf-freefont \
                cups-libs mesa-dri-gallium mesa-gbm \
                dbus dbus-x11 \
                x11vnc python3 py3-pip curl
            ;;
        arch)
            pacman -Syu --noconfirm --needed \
                chromium \
                xorg-server-xvfb xorg-xauth \
                ttf-liberation ttf-dejavu noto-fonts-emoji \
                nss atk cups libdrm libxkbcommon libxcomposite libxdamage \
                libxfixes libxrandr mesa libglvnd alsa-lib pango cairo \
                dbus ca-certificates \
                x11vnc python python-pip curl
            ;;
        *)
            die "Дистрибутив '$DISTRO' не поддерживается. Установите chromium и xvfb вручную."
            ;;
    esac
}

# ---------------------- Установка noVNC + websockify ----------------------
NOVNC_DIR="/opt/novnc"

install_novnc() {
    # websockify через pip (есть не во всех дистрибутивах в пакетах)
    if ! command -v websockify >/dev/null 2>&1; then
        log "Установка websockify через pip..."
        case "$FAMILY" in
            alpine)
                # Alpine: нужны build-base для сборки wheel
                apk add --no-cache build-base python3-dev 2>/dev/null || true
                pip3 install --break-system-packages websockify 2>/dev/null || \
                pip3 install websockify 2>/dev/null || true
                ;;
            debian)
                pip3 install --break-system-packages websockify 2>/dev/null || \
                pip3 install websockify 2>/dev/null || true
                ;;
            *)
                pip3 install websockify 2>/dev/null || true
                ;;
        esac
    fi

    # noVNC — клонируем release-архив (не требует git, качаем tarball)
    if [ ! -d "$NOVNC_DIR" ] || [ ! -f "$NOVNC_DIR/vnc.html" ]; then
        log "Установка noVNC в $NOVNC_DIR ..."
        mkdir -p "$NOVNC_DIR"
        local tmpdir
        tmpdir="$(mktemp -d)"
        # Временно отключаем set -e: сетевые вызовы могут падать,
        # но это не должно валить весь скрипт.
        set +e
        if command -v curl >/dev/null 2>&1; then
            curl -fsSL --connect-timeout 15 --max-time 60 \
                 https://github.com/novnc/noVNC/archive/refs/tags/v1.7.0.tar.gz \
                 -o "$tmpdir/novnc.tar.gz"
        elif command -v wget >/dev/null 2>&1; then
            wget -q --timeout=60 \
                 -O "$tmpdir/novnc.tar.gz" \
                 https://github.com/novnc/noVNC/archive/refs/tags/v1.7.0.tar.gz
        fi
        local dl_rc=$?
        set -e
        if [ "$dl_rc" -eq 0 ] && [ -s "$tmpdir/novnc.tar.gz" ]; then
            tar -xzf "$tmpdir/novnc.tar.gz" -C "$tmpdir"
            cp -a "$tmpdir"/noVNC-*/. "$NOVNC_DIR/"
            # делаем vnc.html стартовой страницей
            [ -f "$NOVNC_DIR/vnc.html" ] && cp "$NOVNC_DIR/vnc.html" "$NOVNC_DIR/index.html" 2>/dev/null || true
            log "noVNC установлен в $NOVNC_DIR"
        else
            warn "Не удалось скачать noVNC (нет сети/блокировка github?)."
            warn "Попробуйте: wget -qO- https://github.com/novnc/noVNC/archive/refs/tags/v1.7.0.tar.gz | tar -xz -C $NOVNC_DIR --strip-components=1"
        fi
        rm -rf "$tmpdir"
    else
        log "noVNC уже установлен в $NOVNC_DIR"
    fi
}

# ---------------------- Поиск бинарника chromium ----------------------
find_chromium() {
    for c in chromium chromium-browser google-chrome google-chrome-stable chrome; do
        if command -v "$c" >/dev/null 2>&1; then
            command -v "$c"
            return 0
        fi
    done
    # нередкие абсолютные пути
    for p in /usr/bin/chromium /usr/bin/chromium-browser /usr/bin/google-chrome \
             /usr/bin/google-chrome-stable /snap/bin/chromium \
             /usr/lib/chromium-browser/chromium-browser; do
        [ -x "$p" ] && { echo "$p"; return 0; }
    done
    return 1
}

# ---------------------- dbus: системная + сессионная шина ----------------------
# Chromium на сервере спамит "Failed to connect to the bus", если нет
# DBUS_SESSION_BUS_ADDRESS. Поднимаем системную шину и храним сессионную.
DBUS_ENV_FILE="/etc/profile.d/chromium-dbus.sh"

ensure_dbus() {
    # Системная шина
    if ! pgrep -x dbus-daemon >/dev/null 2>&1; then
        if command -v dbus-daemon >/dev/null 2>&1; then
            log "Запуск системной dbus-daemon..."
            mkdir -p /run/dbus /var/run/dbus
            dbus-daemon --system --fork 2>/dev/null || true
        fi
    fi

    # Сессионная шина — запускаем один раз и сохраняем адрес в profile.d,
    # чтобы он был доступен в новых шеллах (и в chromium-console).
    local sess_dir="/run/chromium-dbus"
    mkdir -p "$sess_dir"

    # Запускаем сессионную шину, только если её ещё нет (проверяем валидность адреса).
    start_session_bus() {
        command -v dbus-launch >/dev/null 2>&1 || return 1
        local out addr pid
        out="$(dbus-launch --sh-syntax 2>/dev/null || true)"
        [ -n "$out" ] || return 1
        addr="$(printf '%s\n' "$out" | sed -n "s/^DBUS_SESSION_BUS_ADDRESS='\(.*\)'; export.*$/\1/p")"
        pid="$(printf '%s\n' "$out"  | sed -n 's/^DBUS_SESSION_BUS_PID=\([0-9]*\);.*$/\1/p')"
        [ -n "$addr" ] || return 1
        echo "$addr" > "$sess_dir/session_bus_address"
        [ -n "$pid" ] && echo "$pid" > "$sess_dir/session_bus_pid"
        export DBUS_SESSION_BUS_ADDRESS="$addr"
        return 0
    }

    local need_start=1
    if [ -f "$sess_dir/session_bus_address" ]; then
        local cached
        cached="$(cat "$sess_dir/session_bus_address")"
        # Проверяем, что адрес валидный и шина отвечает
        if [ -n "$cached" ] && command -v dbus-send >/dev/null 2>&1; then
            if DBUS_SESSION_BUS_ADDRESS="$cached" dbus-send --session \
                   --dest=org.freedesktop.DBus --type=method_call \
                   --print-reply /org/freedesktop/DBus org.freedesktop.DBus.ListNames \
                   >/dev/null 2>&1; then
                need_start=0
            fi
        elif [ -n "$cached" ]; then
            need_start=0
        fi
    fi

    if [ "$need_start" -eq 1 ]; then
        log "Запуск сессионной dbus-daemon..."
        start_session_bus || warn "Не удалось запустить сессионную dbus — Chromium будет шуметь в лог."
    fi

    # /etc/profile.d подхватывается новыми login-шеллами; source-им прямо тут
    cat > "$DBUS_ENV_FILE" <<'EOF'
# Автогенерируется setup-chromium-vps.sh — адрес сессионной dbus-шины для Chromium.
if [ -f /run/chromium-dbus/session_bus_address ]; then
    addr="$(cat /run/chromium-dbus/session_bus_address)"
    [ -n "$addr" ] && export DBUS_SESSION_BUS_ADDRESS="$addr"
fi
EOF
    chmod +x "$DBUS_ENV_FILE"
}

# ---------------------- Обёртка chromium-console ----------------------
WRAPPER="/usr/local/bin/chromium-console"

install_wrapper() {
    local chrome_bin="$1"
    log "Создание обёртки ${C_C}${WRAPPER}${C_N} -> ${chrome_bin}"

    cat > "$WRAPPER" <<EOF
#!/usr/bin/env bash
# chromium-console — запуск Chromium на VPS без физического монитора.
# Использует виртуальный дисплей через Xvfb, если нет реального \$DISPLAY.
# Шум dbus/предупреждения Chromium пишется в /tmp/chromium-console.log,
# в консоль попадает только явный вывод (DOM, скриншоты и т.д.).
#
# Примеры:
#   chromium-console https://example.com
#   chromium-console --headless --dump-dom https://example.com
#   chromium-console --headless --screenshot=/tmp/shot.png --window-size=1280,800 https://example.com
#   chromium-console --verbose https://example.com   # показывать stderr Chromium

CHROME="${chrome_bin}"
LOGFILE="\${CHROMIUM_CONSOLE_LOG:-/tmp/chromium-console.log}"
VERBOSE=0
for a in "\$@"; do
    case "\$a" in
        --verbose|-v) VERBOSE=1; shift;;
    esac
done

# --- Сессионная dbus-шина (борьба со спамом "Failed to connect to the bus") ---
ensure_dbus_session() {
    # Если адрес уже задан и валиден — выходим
    if [ -n "\${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
        return 0
    fi
    # Берём сохранённый адрес, если шина жива
    if [ -f /run/chromium-dbus/session_bus_address ]; then
        local addr
        addr="\$(cat /run/chromium-dbus/session_bus_address 2>/dev/null)"
        if [ -n "\$addr" ]; then
            export DBUS_SESSION_BUS_ADDRESS="\$addr"
            return 0
        fi
    fi
    # Иначе поднимаем новую сессионную шину прямо сейчас
    if command -v dbus-launch >/dev/null 2>&1; then
        local out
        out="\$(dbus-launch --sh-syntax 2>/dev/null || true)"
        if [ -n "\$out" ]; then
            local a p
            a="\$(printf '%s\n' "\$out" | sed -n "s/^DBUS_SESSION_BUS_ADDRESS='\(.*\)'; export.*\$/\1/p")"
            p="\$(printf '%s\n' "\$out" | sed -n 's/^DBUS_SESSION_BUS_PID=\([0-9]*\);.*\$/\1/p')"
            if [ -n "\$a" ]; then
                export DBUS_SESSION_BUS_ADDRESS="\$a"
                mkdir -p /run/chromium-dbus
                echo "\$a" > /run/chromium-dbus/session_bus_address
                [ -n "\$p" ] && echo "\$p" > /run/chromium-dbus/session_bus_pid
                return 0
            fi
        fi
    fi
    return 0
}
ensure_dbus_session

NEEDS_XVFB=0
# Если уже есть DISPLAY и X-сервер отвечает — не запускаем Xvfb
if [ -z "\${DISPLAY:-}" ]; then
    NEEDS_XVFB=1
fi

# Флаги для серверного окружения (стабильность без GUI + меньше шума)
SERVER_FLAGS=(
    --no-sandbox
    --disable-gpu
    --disable-dev-shm-usage
    --disable-software-rasterizer
    --disable-features=DefaultOSPasswordStorage
    --password-store=basic
    --disable-extensions
    --disable-background-networking
    --disable-sync
    --disable-translate
    --disable-default-apps
    --no-first-run
    --disable-breakpad
)

XVFB_PID=""
cleanup() {
    if [ -n "\$XVFB_PID" ]; then
        kill "\$XVFB_PID" 2>/dev/null || true
        wait "\$XVFB_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT INT TERM

if [ "\$NEEDS_XVFB" -eq 1 ]; then
    # Подбираем свободный номер дисплея
    for d in 99 98 97 96 95 94 93 92 91 90; do
        if ! [ -e /tmp/.X\$d-lock ]; then
            DISPLAY_NUM=\$d; break
        fi
    done
    DISPLAY_NUM="\${DISPLAY_NUM:-99}"
    export DISPLAY=":\$DISPLAY_NUM"
    Xvfb "\$DISPLAY" -screen 0 1280x800x24 -ac +extension RANDR >>"\$LOGFILE" 2>&1 &
    XVFB_PID=\$!
    # даём Xvfb время подняться
    for i in 1 2 3 4 5 6 7 8 9 10; do
        [ -e /tmp/.X\$DISPLAY_NUM-lock ] && break
        sleep 0.2
    done
fi

# Шум Chromium (dbus и пр.) отправляем в лог; stdout браузера — в консоль.
# Если доступен dbus-run-session — оборачиваем запуск в него: это создаёт
# полноценную сессионную шину на лету (решает "Could not parse server address"
# на Alpine, где dbus-launch капризничает).
RUNNER=""
if command -v dbus-run-session >/dev/null 2>&1 && [ -z "\${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
    RUNNER="dbus-run-session"
fi

if [ "\$VERBOSE" -eq 1 ]; then
    if [ -n "\$RUNNER" ]; then
        \$RUNNER "\$CHROME" "\${SERVER_FLAGS[@]}" "\$@"
    else
        "\$CHROME" "\${SERVER_FLAGS[@]}" "\$@"
    fi
    exit \$?
else
    if [ -n "\$RUNNER" ]; then
        \$RUNNER "\$CHROME" "\${SERVER_FLAGS[@]}" "\$@" 2>>"\$LOGFILE"
    else
        "\$CHROME" "\${SERVER_FLAGS[@]}" "\$@" 2>>"\$LOGFILE"
    fi
    rc=\$?
    [ \$rc -ne 0 ] && echo "[chromium-console] exited \$rc; детали: \$LOGFILE (или --verbose)" >&2
    exit \$rc
fi
EOF
    chmod +x "$WRAPPER"
}

# ---------------------- Обёртка chromium-vnc (noVNC веб-доступ) ----------------------
VNC_WRAPPER="/usr/local/bin/chromium-vnc"

install_vnc_wrapper() {
    local chrome_bin="$1"
    [ -d "$NOVNC_DIR" ] && [ -f "$NOVNC_DIR/vnc.html" ] || { warn "noVNC не установлен — chromium-vnc не создаётся."; return 0; }
    command -v x11vnc >/dev/null 2>&1 || { warn "x11vnc не установлен — chromium-vnc не создаётся."; return 0; }
    command -v websockify >/dev/null 2>&1 || { warn "websockify не установлен — chromium-vnc не создаётся."; return 0; }

    log "Создание обёртки ${C_C}${VNC_WRAPPER}${C_N}"

    cat > "$VNC_WRAPPER" <<EOF
#!/usr/bin/env bash
# chromium-vnc — запуск Chromium на виртуальном дисплее с веб-доступом через noVNC.
# Вы запускаете: chromium-vnc https://example.com
# В ответ получаете URL вида http://ВАШ-VPS:6080/vnc.html — открываете в браузере
# и видите/управляете Chromium удалённо.
#
# Опции:
#   --port 6080     порт веб-интерфейса noVNC (по умолчанию 6080)
#   --size 1280x800 размер виртуального экрана (по умолчанию 1280x800)
#   --vnc-pass "секрет"  пароль VNC (по умолчанию без пароля, доступ только локальный)

CHROME="${chrome_bin}"
NOVNC_DIR="${NOVNC_DIR}"
LOGFILE="\${CHROMIUM_VNC_LOG:-/tmp/chromium-vnc.log}"
WEB_PORT=6080
SCREEN_SIZE="1280x800"
VNC_PASS=""
URLS=()

while [ \$# -gt 0 ]; do
    case "\$1" in
        --port) WEB_PORT="\$2"; shift 2;;
        --size) SCREEN_SIZE="\$2"; shift 2;;
        --vnc-pass) VNC_PASS="\$2"; shift 2;;
        *) URLS+=("\$1"); shift;;
    esac
done

if [ \${#URLS[@]} -eq 0 ]; then
    echo "Использование: chromium-vnc [--port 6080] [--size 1280x800] [--vnc-pass SECRET] URL [URL...]"
    echo "Пример:       chromium-vnc https://example.com"
    exit 1
fi

# --- dbus сессионная шина ---
if [ -z "\${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -f /run/chromium-dbus/session_bus_address ]; then
    export DBUS_SESSION_BUS_ADDRESS="\$(cat /run/chromium-dbus/session_bus_address 2>/dev/null)"
fi
if [ -z "\${DBUS_SESSION_BUS_ADDRESS:-}" ] && command -v dbus-run-session >/dev/null 2>&1; then
    # обернём весь запуск в dbus-run-session позже, если шины нет
    DBUS_WRAP="dbus-run-session"
else
    DBUS_WRAP=""
fi

# --- Виртуальный дисплей ---
DISPLAY_NUM=""
for d in 99 98 97 96 95 94 93 92 91 90; do
    if ! [ -e /tmp/.X\$d-lock ]; then
        DISPLAY_NUM=\$d; break
    fi
done
DISPLAY_NUM="\${DISPLAY_NUM:-99}"
export DISPLAY=":\$DISPLAY_NUM"

XVFB_PID=""
VNC_PID=""
WS_PID=""

cleanup() {
    [ -n "\$WS_PID" ]  && kill "\$WS_PID"  2>/dev/null || true
    [ -n "\$VNC_PID" ] && kill "\$VNC_PID" 2>/dev/null || true
    [ -n "\$XVFB_PID" ] && kill "\$XVFB_PID" 2>/dev/null || true
    wait 2>/dev/null || true
}
trap cleanup EXIT INT TERM

: > "\$LOGFILE"

log2() { printf '[chromium-vnc] %s\n' "\$*"; }

log2 "Запуск Xvfb на \$DISPLAY (\$SCREEN_SIZE)..."
Xvfb "\$DISPLAY" -screen 0 "\${SCREEN_SIZE}x24" -ac +extension RANDR >>"\$LOGFILE" 2>&1 &
XVFB_PID=\$!
for i in 1 2 3 4 5 6 7 8 9 10; do
    [ -e /tmp/.X\$DISPLAY_NUM-lock ] && break
    sleep 0.2
done

log2 "Запуск x11vnc (дисплей \$DISPLAY)..."
VNC_ARGS=(-display "\$DISPLAY" -rfbport 5900 -forever -shared -bg -o "\$LOGFILE")
if [ -n "\$VNC_PASS" ]; then
    x11vnc -storepasswd "\$VNC_PASS" /tmp/chromium-vnc.pass 2>/dev/null
    VNC_ARGS+=(-rfbauth /tmp/chromium-vnc.pass)
else
    VNC_ARGS+=(-nopw)
fi
x11vnc "\${VNC_ARGS[@]}" >>"\$LOGFILE" 2>&1
sleep 0.5

log2 "Запуск websockify (noVNC) на порту \$WEB_PORT..."
websockify --web "\$NOVNC_DIR" "\$WEB_PORT" localhost:5900 >>"\$LOGFILE" 2>&1 &
WS_PID=\$!
sleep 0.5

# Узнаём внешний IP для подсказки
EXT_IP="\$(curl -fsSL ifconfig.me 2>/dev/null || hostname -I 2>/dev/null | awk '{print \$1}')"
[ -z "\$EXT_IP" ] && EXT_IP="ВАШ-VPS-IP"
# IPv6-адрес нужно брать в квадратные скобки для URL
if printf '%s' "\$EXT_IP" | grep -q ':'; then
    EXT_IP="[\$EXT_IP]"
fi

echo
log2 "Готово. Откройте в браузере:"
echo "      ${C_C}http://\$EXT_IP:\$WEB_PORT/vnc.html${C_N}"
echo
log2 "Chromium откроется с URL: \${URLS[*]}"
[ -n "\$VNC_PASS" ] && log2 "Пароль VNC: \$VNC_PASS"
log2 "Логи: \$LOGFILE"
log2 "Остановить: Ctrl+C"
echo

SERVER_FLAGS=(
    --no-sandbox --disable-gpu --disable-dev-shm-usage --disable-software-rasterizer
    --disable-features=DefaultOSPasswordStorage --password-store=basic
    --disable-extensions --disable-background-networking --disable-sync
    --disable-translate --disable-default-apps --no-first-run --disable-breakpad
)

if [ -n "\$DBUS_WRAP" ]; then
    \$DBUS_WRAP "\$CHROME" "\${SERVER_FLAGS[@]}" "\${URLS[@]}" >>"\$LOGFILE" 2>&1
else
    "\$CHROME" "\${SERVER_FLAGS[@]}" "\${URLS[@]}" >>"\$LOGFILE" 2>&1
fi
rc=\$?
log2 "Chromium завершился (код \$rc). Останавливаю VNC/websockify."
exit \$rc
EOF
    chmod +x "$VNC_WRAPPER"
}

# ---------------------- Main ----------------------
main() {
    log "Установка зависимостей и Chromium..."
    install_pkgs

    ensure_dbus

    CHROME_BIN="$(find_chromium)" || die "Chromium не найден после установки. Проверьте вывод выше."
    log "Найден Chromium: ${C_C}${CHROME_BIN}${C_N}"

    install_wrapper "$CHROME_BIN"

    log "Установка noVNC для удалённого доступа к окну браузера..."
    install_novnc
    install_vnc_wrapper "$CHROME_BIN"

    echo
    log "${C_G}Готово!${C_N} Chromium установлен и готов к запуску из консоли."
    echo
    printf "  ${C_C}chromium-console --headless --dump-dom https://example.com${C_N}\n"
    printf "  ${C_C}chromium-console --headless --screenshot=/tmp/shot.png --window-size=1280,800 https://example.com${C_N}\n"
    printf "  ${C_C}chromium-console https://example.com${C_N}  (на виртуальном дисплее)\n"
    printf "  ${C_C}chromium-vnc https://example.com${C_N}  (веб-доступ к окну через noVNC)\n"
    printf "  ${C_C}chromium-console --verbose https://example.com${C_N}   (показывать stderr Chromium)\n"
    echo
    printf "  Версия: "; "$CHROME_BIN" --version 2>/dev/null || true
    echo
    warn "Шум Chromium (dbus/предупреждения) пишется в /tmp/chromium-console.log."
    warn "Чтобы видеть его прямо в консоли — добавьте флаг --verbose."
    echo
}

main "$@"

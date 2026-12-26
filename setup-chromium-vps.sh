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
#
# Использование:
#   sudo bash setup-chromium-vps.sh
#
# После установки:
#   chromium-console https://example.com        # запуск с виртуальным дисплеем
#   chromium-console --headless --dump-dom https://example.com   # headless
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
                libcairo2 dbus-x11 ca-certificates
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
                dbus-x11 ca-certificates
            ;;
        fedora)
            dnf install -y \
                chromium \
                xorg-x11-server-Xvfb xorg-x11-xauth \
                liberation-fonts dejavu-sans-fonts google-noto-emoji-fonts \
                nss atk cups-libs libdrm libxkbcommon libXcomposite libXdamage \
                libXfixes libXrandr mesa-libgbm alsa-lib pango cairo \
                dbus-x11 ca-certificates
            ;;
        alpine)
            apk update
            apk add --no-cache \
                chromium chromium-chromedriver \
                xvfb \
                font-noto font-dejavu font-liberation \
                nss freetype harfbuzz ttf-freefont \
                cups-libs mesa-dri-gallium mesa-gbm \
                dbus dbus-x11
            ;;
        arch)
            pacman -Syu --noconfirm --needed \
                chromium \
                xorg-server-xvfb xorg-xauth \
                ttf-liberation ttf-dejavu noto-fonts-emoji \
                nss atk cups libdrm libxkbcommon libxcomposite libxdamage \
                libxfixes libxrandr mesa libglvnd alsa-lib pango cairo \
                dbus ca-certificates
            ;;
        *)
            die "Дистрибутив '$DISTRO' не поддерживается. Установите chromium и xvfb вручную."
            ;;
    esac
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

# ---------------------- Main ----------------------
main() {
    log "Установка зависимостей и Chromium..."
    install_pkgs

    ensure_dbus

    CHROME_BIN="$(find_chromium)" || die "Chromium не найден после установки. Проверьте вывод выше."
    log "Найден Chromium: ${C_C}${CHROME_BIN}${C_N}"

    install_wrapper "$CHROME_BIN"

    echo
    log "${C_G}Готово!${C_N} Chromium установлен и готов к запуску из консоли."
    echo
    printf "  ${C_C}chromium-console https://example.com${C_N}\n"
    printf "  ${C_C}chromium-console --headless --dump-dom https://example.com${C_N}\n"
    printf "  ${C_C}chromium-console --headless --screenshot=/tmp/shot.png --window-size=1280,800 https://example.com${C_N}\n"
    printf "  ${C_C}chromium-console --verbose https://example.com${C_N}   (показывать stderr Chromium)\n"
    echo
    printf "  Версия: "; "$CHROME_BIN" --version 2>/dev/null || true
    echo
    warn "Шум Chromium (dbus/предупреждения) пишется в /tmp/chromium-console.log."
    warn "Чтобы видеть его прямо в консоли — добавьте флаг --verbose."
    echo
}

main "$@"

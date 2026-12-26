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
#   4. Создаёт команду-обёртку `chromium-console`, которая запускает браузер
#      на виртуальном дисплее с нужными флагами для сервера.
#   5. (Опционально) включает headless-режим флагом --headless.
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
if [ -t 1 ]; then
    C_G='\033[0;32m'; C_R='\033[0;31m'; C_Y='\033[1;33m'; C_C='\033[0;36m'; C_N='\033[0m'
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
                dbus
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

# ---------------------- Обёртка chromium-console ----------------------
WRAPPER="/usr/local/bin/chromium-console"

install_wrapper() {
    local chrome_bin="$1"
    log "Создание обёртки ${C_C}${WRAPPER}${C_N} -> ${chrome_bin}"

    cat > "$WRAPPER" <<EOF
#!/usr/bin/env bash
# chromium-console — запуск Chromium на VPS без физического монитора.
# Использует виртуальный дисплей через Xvfb, если нет реального \$DISPLAY.
#
# Примеры:
#   chromium-console https://example.com
#   chromium-console --headless --dump-dom https://example.com
#   chromium-console --headless --screenshot=/tmp/shot.png --window-size=1280,800 https://example.com

CHROME="${chrome_bin}"
NEEDS_XVFB=0

# Если уже есть DISPLAY и X-сервер отвечает — не запускаем Xvfb
if [ -z "\${DISPLAY:-}" ]; then
    NEEDS_XVFB=1
fi

# Флаги для серверного окружения (стабильность без GUI)
SERVER_FLAGS=(
    --no-sandbox
    --disable-gpu
    --disable-dev-shm-usage
    --disable-software-rasterizer
)

if [ "\$NEEDS_XVFB" -eq 1 ]; then
    # Подбираем свободный номер дисплея
    for d in 99 98 97 96 95; do
        if ! [ -e /tmp/.X\$d-lock ]; then
            DISPLAY_NUM=\$d; break
        fi
    done
    DISPLAY_NUM="\${DISPLAY_NUM:-99}"
    export DISPLAY=":\$DISPLAY_NUM"
    Xvfb "\$DISPLAY" -screen 0 1280x800x24 -ac +extension RANDR >/tmp/xvfb-chromium.log 2>&1 &
    XVFB_PID=\$!
    # даём Xvfb время подняться
    for i in 1 2 3 4 5 6 7 8 9 10; do
        [ -e /tmp/.X\$DISPLAY_NUM-lock ] && break
        sleep 0.2
    done
    trap 'kill \$XVFB_PID 2>/dev/null || true' EXIT INT TERM
fi

exec "\$CHROME" "\${SERVER_FLAGS[@]}" "\$@"
EOF
    chmod +x "$WRAPPER"
}

# ---------------------- Проверка dbus ----------------------
ensure_dbus() {
    if ! pgrep -x dbus-daemon >/dev/null 2>&1; then
        if command -v dbus-daemon >/dev/null 2>&1; then
            log "Запуск dbus-daemon (нужен chromium)..."
            mkdir -p /run/dbus
            dbus-daemon --system --fork 2>/dev/null || \
                dbus-daemon --session --fork 2>/dev/null || true
        fi
    fi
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
    echo
    printf "  Версия: "; "$CHROME_BIN" --version 2>/dev/null || true
    echo
}

main "$@"

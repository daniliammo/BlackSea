#!/usr/bin/env bash
#
# собрать-weston.sh — собрать weston (meson/ninja) из субмодуля Программы/weston
# и разложить артефакты в rootfs. Вызывается оркестратором (основа.c) как
# спец-шаг: weston на meson, а не make, поэтому обычным правилом не собирается.
#
# Требует на хосте: meson, ninja и dev-зависимости weston (wayland, wayland-
# protocols, libinput, pixman, libxkbcommon, cairo, pango, Mesa/EGL и т.д.).
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/Программы/weston"
TARGET_KERNEL="${TARGET_KERNEL:-linux}"
SYSROOT="${FREEBSD_SYSROOT:-$ROOT/Сборка/sysroot-freebsd}"
PREFIX="/usr/local"          # ЛОГИЧЕСКИЙ префикс: RUNPATH и абсолютные пути хелперов
                             # weston зашиты сюда (в rootfs целевой ОС /usr/local есть).
if [[ "$TARGET_KERNEL" == "freebsd" ]]; then
    BUILD="$SRC/build-freebsd"
    ROOTFS_DIR="$ROOT/rootfs-freebsd"
    LIBDIR="$PREFIX/lib"
    CROSS_FILE="$SYSROOT/meson-freebsd.ini"
    MESON_CROSS_OPTS="--cross-file=$CROSS_FILE -Dlibdir=lib -Db_lundef=false"
else
    BUILD="$SRC/build"       # каталог сборки (в .gitignore weston)
    ROOTFS_DIR="$ROOT/rootfs"
    LIBDIR="$PREFIX/lib/x86_64-linux-gnu"
    MESON_CROSS_OPTS=""
fi
STAGE="$BUILD/stage"         # staging-каталог установки (пользовательский; = $DESTDIR)
# Лёгкий набор опций по умолчанию: цель — DRM-десктоп (pixman/GL), без удалёнок,
# X11, Lua-шелла и тест/демо-клиентов. Каждый пункт тянет свои dev-зависимости —
# отключение делает сборку и надёжнее (не падает без liblua/freerdp/…), и легче.
# Полностью переопределяется: WESTON_MESON_OPTS="-Dfoo=bar ...".
DEFAULT_MESON_OPTS="
  -Dbuildtype=release
  -Dstrip=true
  -Dbackend-x11=false
  -Dbackend-headless=false
  -Dxwayland=false
  -Dshell-lua=false
  -Dshell-kiosk=false
  -Dshell-ivi=false
  -Dbackend-rdp=false
  -Dbackend-vnc=false
  -Dbackend-pipewire=false
  -Drenderer-vulkan=false
  -Dsystemd=false
  -Dcolor-management-lcms=true
  -Dtests=false
  -Ddemo-clients=false
  -Dsimple-clients=
  -Dtools=terminal,debug,info
"
# Примечание: рендереры и color-lcms — dlopen-модули (gl-renderer.so,
# color-lcms.so). В память грузится только выбранный рендерер; color-lcms.so —
# лишь когда включено управление цветом. Поэтому их держим модулями, не статикой.
MESON_OPTS="${WESTON_MESON_OPTS:-$DEFAULT_MESON_OPTS}"

# sudo НЕ нужен: устанавливаем в staging-каталог ($STAGE), а не в системный /usr/local.
# Раскладку в rootfs делает добавить_программу.sh (тоже без рута). Образ (создать_образ.sh)
# по-прежнему требует рут — loop/mount/parted — но это отдельный шаг.

info() { printf '\033[1;34m»\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m✗\033[0m %s\n' "$*" >&2; }

[[ -f "$SRC/meson.build" ]] || { err "нет исходников weston: $SRC (субмодуль не инициализирован?)"; exit 1; }
[[ -x "$ROOT/добавить_программу.sh" ]] || { err "нет $ROOT/добавить_программу.sh"; exit 1; }

# --- ПОЛИТИКА: требуем СВЕЖИЙ тулчейн (старьё/легаси в проекте не держим) ------
# apt замораживает meson на старой версии (Ubuntu 24.04 → 1.3.2), а она не умеет
# ряд вещей (напр. класть InternalDependency в Requires.private) → сборка weston
# падала, приходилось костылять. Костыль убран (см. отсутствие «патча №2» ниже):
# просто требуем свежий meson (>= MESON_MIN), который это умеет сам. Ставить
# последний: `pip install -U meson ninja` (на CI — из venv, см. .github/workflows/ci.yml).
MESON_MIN="1.10"
NINJA_MIN="1.10"
# ver_lt A B → истина, если B СТАРЕЕ A (have B < min A). sort -V: если минимум не
# оказался наименьшим в паре, значит have меньше минимума.
ver_lt() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" != "$1" ]; }
command -v meson >/dev/null || { err "нет meson. Поставь ПОСЛЕДНИЙ: pip install -U meson"; exit 1; }
command -v ninja >/dev/null || { err "нет ninja. Поставь ПОСЛЕДНИЙ: pip install -U ninja"; exit 1; }
meson_ver="$(meson --version 2>/dev/null || echo 0)"
ninja_ver="$(ninja --version 2>/dev/null || echo 0)"
if ver_lt "$MESON_MIN" "$meson_ver"; then
    err "нужен meson >= $MESON_MIN (есть $meson_ver). Старый meson НЕ поддерживается — обнови: pip install -U meson"
    exit 1
fi
if ver_lt "$NINJA_MIN" "$ninja_ver"; then
    err "нужен ninja >= $NINJA_MIN (есть $ninja_ver). Обнови: pip install -U ninja"
    exit 1
fi
info "тулчейн: meson $meson_ver, ninja $ninja_ver (требуется >= $MESON_MIN / $NINJA_MIN)"

# 0. Fallback-subproject'ы для wayland-стека, чтобы сборка НЕ зависела от версий
#    хостовых библиотек. weston 16.0.0 требует свежие wayland-protocols (>= 1.46)
#    и wayland-scanner (>= 1.25 для protocols 1.49), но апстрим не поставляет
#    нужных .wrap, а на типовом хосте (GitHub runner, Ubuntu 24.04) стек старый
#    (protocols 1.45, scanner 1.22) → meson падает. Генерируем .wrap до setup и
#    ФОРСИМ их через --force-fallback-for (см. FORCE_FALLBACK ниже): meson тянет
#    и собирает пинованные версии из исходников, игнорируя системные. Это делает
#    сборку воспроизводимой на любом ПК (нужны лишь сурсы + тулчейн, не конкретные
#    версии libwayland-dev). Источник — канонический freedesktop gitlab (надёжного
#    github-зеркала wayland нет; оттуда же тянется display-info). Все клоны shallow
#    (depth = 1), пинятся на теги (тег fetch-абелен на depth 1, в отличие от SHA).
#    display-info оставляем на 0.2.0 — эту версию API weston 16.0.0 и поддерживает
#    (0.3/0.4 ломают сборку weston); апстримный .wrap просто дублируем с depth=1.
info "Готовлю wrap'ы wayland-стека (форсированные fallback-subproject'ы)…"
mkdir -p "$SRC/subprojects"
cat > "$SRC/subprojects/wayland-protocols.wrap" <<'WRAP'
[wrap-git]
directory = wayland-protocols
url = https://gitlab.freedesktop.org/wayland/wayland-protocols.git
revision = 1.49
depth = 1

[provide]
wayland-protocols = wayland_protocols
WRAP
cat > "$SRC/subprojects/wayland.wrap" <<'WRAP'
[wrap-git]
directory = wayland
url = https://gitlab.freedesktop.org/wayland/wayland.git
revision = 1.26.0
depth = 1

[provide]
dependency_names = wayland-client, wayland-server, wayland-cursor, wayland-egl, wayland-scanner
WRAP
cat > "$SRC/subprojects/display-info.wrap" <<'WRAP'
[wrap-git]
directory = display-info
url = https://gitlab.freedesktop.org/emersion/libdisplay-info.git
revision = 0.2.0
depth = 1

[provide]
libdisplay-info = libdisplay_info_dep
WRAP

# Нейтрализуем nested-wrap `edid-decode` из libdisplay-info. Её test/meson.build
# делает `subproject('edid-decode', required: false)`, а тот .wrap тянет
# git.linuxtv.org (нет depth, полный клон) — сервер регулярно отдаёт 502 и meson
# ПАДАЕТ на setup (частый сбой CI: «failed to clone edid…»), хотя edid-decode
# нужен ЛИШЬ тестам libdisplay-info, а тесты мы не собираем. meson ищет
# subproject'ы в ОБЩЕМ (верхнем) каталоге subprojects/, поэтому кладём сюда
# ПУСТОЙ subproject `edid-decode` с тем же именем — он перекрывает nested-wrap,
# и сеть для него не трогается вовсе. Идемпотентно.
mkdir -p "$SRC/subprojects/edid-decode"
cat > "$SRC/subprojects/edid-decode/meson.build" <<'MB'
# Заглушка: перекрывает flaky nested-wrap edid-decode (git.linuxtv.org, 502).
# edid-decode нужен только тестам libdisplay-info, которые мы не собираем.
project('edid-decode', version : '0.0.0')
MB

# Патч weston 16.0.0: protocol/meson.build берёт путь до wayland-scanner ТОЛЬКО
# как pkgconfig-переменную. Когда scanner приходит из subproject (наш форс выше),
# это internal-dependency → get_variable(pkgconfig:) падает с «Could not get an
# internal variable». Апстрим для СОСЕДНЕЙ строки (pkgdatadir wayland-protocols)
# уже указывает и pkgconfig, и internal — а для scanner забыл. Правим ту же строку
# симметрично. Идемпотентно: якорь на закрывающей ')', повторный прогон — no-op.
SCANNER_MB="$SRC/protocol/meson.build"
if grep -q "get_variable(pkgconfig: 'wayland_scanner')" "$SCANNER_MB"; then
    info "Патчу protocol/meson.build: internal-fallback для wayland-scanner…"
    sed -i "s/get_variable(pkgconfig: 'wayland_scanner')/get_variable(pkgconfig: 'wayland_scanner', internal: 'wayland_scanner')/" "$SCANNER_MB"
fi

# Патч weston main (после 16.0.0): shared/client-buffer-util.c включает
# «weston-restricted-buffer-client-protocol.h», но dep_client_buffer в
# shared/meson.build не перечисляет этот сгенерированный заголовок. Апстрим не
# замечает: заголовок генерят simple-clients/тесты, а мы их выключаем → сборка
# weston-screenshooter падает «No such file». Дописываем заголовок в sources
# (только .h — интерфейс-символы .c не нужны: enable() не конструктор).
# Идемпотентно: патчим, только если заголовка в блоке ещё нет.
SHARED_MB="$SRC/shared/meson.build"
if grep -q "'client-buffer-util.c'," "$SHARED_MB" &&
   ! sed -n "/^dep_client_buffer = /,/^)/p" "$SHARED_MB" | grep -q weston_restricted_buffer_client_protocol_h; then
    info "Патчу shared/meson.build: заголовок restricted-buffer для client-buffer…"
    sed -i "s/^\(\t*\)'client-buffer-util.c',$/&\n\1weston_restricted_buffer_client_protocol_h,/" "$SHARED_MB"
fi

# (Раньше здесь был «патч №2»: libweston/meson.build генерит .pc с
# «requires_private: deps_for_libweston_users», куда при форсе wayland из
# subproject попадает InternalDependency; СТАРЫЙ meson (1.3.2 из apt) не умел
# класть её в Requires.private и падал. УДАЛЁН: по политике проекта требуем свежий
# meson (>= MESON_MIN, см. проверку версий выше), а он это делает сам — проверено
# на 1.10.1: reconfigure проходит без патча. Старьё не поддерживаем принципиально.)

# Форсим wayland-стек из subproject'ов для Linux (независимость от старых пакетов
# хоста). Для кросс-сборки под FreeBSD все нужные свежие версии (wayland 1.26,
# wayland-protocols 1.50, libdisplay-info 0.4) уже лежат в FreeBSD sysroot.
if [[ "$TARGET_KERNEL" == "freebsd" ]]; then
    FORCE_FALLBACK=""
    SUBPROJ_OPTS=""
else
    FORCE_FALLBACK="--force-fallback-for=wayland,wayland-protocols"
    SUBPROJ_OPTS="
      -Dwayland:documentation=false
      -Dwayland:dtd_validation=false
      -Dwayland:tests=false
      -Dwayland-protocols:tests=false
    "
fi

# 1. Конфигурация meson (идемпотентно) и сборка.
if [[ "$TARGET_KERNEL" == "freebsd" ]]; then
    [[ -f "$CROSS_FILE" ]] || { err "нет cross-file $CROSS_FILE — запусти Сборка/подготовить-freebsd-sysroot.sh"; exit 1; }
    info "Конфигурирую weston (meson, кросс под FreeBSD, prefix=$PREFIX)…"
else
    info "Конфигурирую weston (meson, prefix=$PREFIX)…"
fi
# meson-info появляется только после успешной конфигурации. Если его нет
# (первый запуск или прошлый setup упал) — конфигурируем заново с чистого листа.
if [[ -d "$BUILD/meson-info" ]]; then
    meson setup --reconfigure "$BUILD" "$SRC" --prefix="$PREFIX" $MESON_CROSS_OPTS $FORCE_FALLBACK $SUBPROJ_OPTS $MESON_OPTS || {
        info "reconfigure не удался (старый build-каталог?) — конфигурирую начисто…"
        rm -rf "$BUILD"
        meson setup "$BUILD" "$SRC" --prefix="$PREFIX" $MESON_CROSS_OPTS $FORCE_FALLBACK $SUBPROJ_OPTS $MESON_OPTS
    }
else
    rm -rf "$BUILD"
    meson setup "$BUILD" "$SRC" --prefix="$PREFIX" $MESON_CROSS_OPTS $FORCE_FALLBACK $SUBPROJ_OPTS $MESON_OPTS
fi

info "Собираю weston (ninja, $TARGET_KERNEL)…"
ninja -C "$BUILD"

# 2. Чистим ПРЕДЫДУЩИЕ установки weston (любых версий) из rootfs.
info "Убираю прошлые установки weston из $ROOTFS_DIR…"
# shellcheck disable=SC2086  # намеренный glob-разворот путей weston
rm -rf "$ROOTFS_DIR$LIBDIR"/libweston-* "$ROOTFS_DIR$LIBDIR"/weston \
       "$ROOTFS_DIR"/lib64/libweston-*.so* "$ROOTFS_DIR"/lib/libweston-*.so* \
       "$ROOTFS_DIR"/bin/weston "$ROOTFS_DIR"/bin/weston-* \
       "$ROOTFS_DIR"/usr/local/libexec/weston-*

# 3. Установка в STAGING ($STAGE), НЕ в системный /usr/local.
info "Устанавливаю weston в staging ($STAGE)…"
rm -rf "$STAGE"
DESTDIR="$STAGE" ninja -C "$BUILD" install
STAGED="$STAGE$PREFIX"                  # = $STAGE/usr/local

# 4. Раскладка в rootfs.
info "Раскладываю weston в $ROOTFS_DIR…"
TARGET_KERNEL="$TARGET_KERNEL" FREEBSD_SYSROOT="$SYSROOT" \
    DESTDIR="$STAGE" "$ROOT/добавить_программу.sh" \
    "$STAGED/bin/weston" \
    "$STAGED/bin/weston-terminal" \
    "$STAGED/libexec/weston-desktop-shell" \
    "$STAGED/libexec/weston-keyboard"

# 5. Иконки/данные weston (их добавить_программу.sh не копирует) — из staging.
info "Копирую данные weston (иконки)…"
mkdir -p "$ROOTFS_DIR$PREFIX/share/weston"
cp -a "$STAGED/share/weston/." "$ROOTFS_DIR$PREFIX/share/weston/"

info "weston собран ($TARGET_KERNEL, staging, без sudo) и разложен в $ROOTFS_DIR."

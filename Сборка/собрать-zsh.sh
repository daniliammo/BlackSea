#!/usr/bin/env bash
#
# собрать-zsh.sh — собрать zsh из субмодуля Программы/zsh и установить его в
# rootfs как /bin/zsh + симлинк /bin/sh → zsh (при вызове как sh zsh сам
# переходит в режим POSIX-совместимости).
#
# Вызывается оркестратором (Сборка/основа.c) как спец-шаг: у zsh в git нет
# готового Makefile (требуется autoconf/configure).
#
# Требует на хосте: autoconf, libncurses-dev (tinfo/ncursesw), make, gcc.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/Программы/zsh"
TARGET_KERNEL="${TARGET_KERNEL:-linux}"
CROSS_DIR="$ROOT/Сборка/кросс"
SYSROOT="${FREEBSD_SYSROOT:-$ROOT/Сборка/sysroot-freebsd}"

if [[ "$TARGET_KERNEL" == "freebsd" ]]; then
    ROOTFS_DIR="$ROOT/rootfs-freebsd"
    # Копируем исходники в отдельный obj-каталог (in-tree для zsh): VPATH-сборка
    # zsh ломается на подкаталогах Src/{Builtins,Modules,Zle}, если в $SRC уже
    # собиралась Linux-версия.
    BUILD="$ROOT/Сборка/obj-freebsd/zsh"
else
    ROOTFS_DIR="$ROOT/rootfs"
    BUILD="$SRC"
fi

info() { printf '\033[1;34m»\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m✗\033[0m %s\n' "$*" >&2; }

[[ -f "$SRC/configure.ac" ]] || { err "нет исходников zsh: $SRC (субмодуль не инициализирован?)"; exit 1; }
[[ -x "$ROOT/добавить_программу.sh" ]] || { err "нет $ROOT/добавить_программу.sh"; exit 1; }

# 1. Генерация configure из configure.ac (git-репозиторий zsh его не хранит).
if [[ ! -x "$SRC/configure" ]]; then
    command -v autoconf >/dev/null || {
        err "нет autoconf (нужен для генерации configure в Программы/zsh)."
        err "Установи: sudo apt-get install -y autoconf"
        exit 1
    }
    command -v autoheader >/dev/null || {
        err "нет autoheader (пакет autoconf)."
        exit 1
    }
    info "Генерирую configure (Util/preconfig)…"
    (cd "$SRC" && ./Util/preconfig)
fi

# 2. Конфигурация: монолитный бинарник без подгружаемых .so-модулей
#    (--disable-dynamic — все модули, включая zle, вкомпилены в сам zsh) и без
#    лишних зависимостей (gdbm/pcre/cap).
#    Для Linux — in-tree (артефакты покрыты .gitignore самого zsh);
#    для FreeBSD — отдельный out-of-tree каталог build-freebsd, чтобы не
#    перетирать Linux-сборку.
mkdir -p "$BUILD"
if [[ ! -f "$BUILD/Makefile" ]]; then
    if [[ "$TARGET_KERNEL" == "freebsd" ]]; then
        info "Готовлю рабочий каталог zsh (freebsd)…"
        rm -rf "$BUILD"
        mkdir -p "$(dirname "$BUILD")"
        cp -a "$SRC" "$BUILD"
        # Очищаем следы возможной хостовой Linux-сборки, оставляя готовый configure.
        (cd "$BUILD" && make distclean >/dev/null 2>&1 || true)
        rm -rf "$BUILD/build-freebsd"
        info "Конфигурирую zsh (кросс под FreeBSD)…"
        (cd "$BUILD" && \
            CC="$CROSS_DIR/x86_64-unknown-freebsd-gcc" \
            AR="$CROSS_DIR/x86_64-unknown-freebsd-ar" \
            RANLIB="$CROSS_DIR/x86_64-unknown-freebsd-ranlib" \
            FREEBSD_SYSROOT="$SYSROOT" \
            zsh_cv_path_signal_h="$SYSROOT/usr/include/sys/signal.h" \
            zsh_cv_path_errno_h="$SYSROOT/usr/include/sys/errno.h" \
            zsh_cv_shared_environ=yes \
            zsh_cv_sys_nis=no \
            zsh_cv_sys_nis_plus=no \
            zsh_cv_func_dlsym_needs_underscore=no \
            zsh_cv_sys_elf=yes \
            zsh_cv_sys_dynamic_execsyms=yes \
            zsh_cv_func_tgetent_accepts_null=yes \
            ac_cv_func_mmap_fixed_mapped=yes \
            ./configure \
                --build="$(cc -dumpmachine)" \
                --host=x86_64-unknown-freebsd \
                --prefix=/usr \
                --bindir=/bin \
                --enable-multibyte \
                --disable-dynamic \
                --disable-gdbm \
                --disable-pcre \
                --disable-cap)
    else
        info "Конфигурирую zsh…"
        (cd "$BUILD" && ./configure \
            --prefix=/usr \
            --bindir=/bin \
            --enable-multibyte \
            --disable-dynamic \
            --disable-gdbm \
            --disable-pcre \
            --disable-cap)
    fi
fi

# 3. Сборка (только сам бинарник в Src/, документацию yodl не трогаем).
#    `headers` прогоняем в 1 поток: mkmakemod.sh создаёт Src/Makemod и
#    подкаталоги Builtins/Modules/Zle, что при параллельном -j даёт гонку.
info "Собираю zsh ($TARGET_KERNEL)…"
make -C "$BUILD/Src" headers
make -C "$BUILD/Src" -j"$(nproc)" zsh

# 4. Установка в rootfs: /bin/zsh + зависимости + симлинк /bin/sh → zsh.
info "Устанавливаю zsh и симлинк /bin/sh в $ROOTFS_DIR…"
TARGET_KERNEL="$TARGET_KERNEL" FREEBSD_SYSROOT="$SYSROOT" \
    INSTALL_AS="/bin/zsh" "$ROOT/добавить_программу.sh" "$BUILD/Src/zsh"
ln -sf zsh "$ROOTFS_DIR/bin/sh"

# 5. Минимальная база terminfo для Linux (без неё ncurses/libtinfo не знает
#    escape-кодов TERM=linux/xterm и Backspace в zsh печатает пробелы).
if [[ "$TARGET_KERNEL" != "freebsd" ]]; then
    for ti_entry in d/dumb l/linux v/vt100 v/vt220 x/xterm x/xterm-256color; do
        for ti_base in /usr/share/terminfo /lib/terminfo /etc/terminfo; do
            if [[ -f "$ti_base/$ti_entry" ]]; then
                mkdir -p "$ROOTFS_DIR/usr/share/terminfo/$(dirname "$ti_entry")"
                cp -L "$ti_base/$ti_entry" "$ROOTFS_DIR/usr/share/terminfo/$ti_entry"
                break
            fi
        done
    done
fi
info "готово: /bin/zsh и /bin/sh → zsh ($TARGET_KERNEL)"

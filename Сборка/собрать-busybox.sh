#!/usr/bin/env bash
#
# собрать-busybox.sh — сборка busybox 1.38.0 из субмодуля Программы/busybox
# для Linux (нативно, по Сборка/busybox.config) и для FreeBSD (кросс-сборка
# clang+lld в Сборка/obj-freebsd/busybox с автоматическим применением
# официальных патчей порта FreeBSD sysutils/busybox).
#
# Сохраняет /bin/zsh и /bin/sh (если уже стоит zsh), а также пользовательские
# скрипты (run-weston, ldd, free и пр.).
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/Программы/busybox"
TARGET_KERNEL="${TARGET_KERNEL:-linux}"
SYSROOT="${FREEBSD_SYSROOT:-$ROOT/Сборка/sysroot-freebsd}"
CROSS_DIR="$ROOT/Сборка/кросс"
PATCH_DIR="$ROOT/Сборка/патчи-busybox-freebsd"
BASE_CFG="$ROOT/Сборка/busybox.config"

info() { printf '\033[1;34m»\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m✓\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m✗\033[0m %s\n' "$*" >&2; }

[[ -f "$SRC/Makefile" ]] || { err "нет исходников busybox: $SRC (субмодуль не инициализирован?)"; exit 1; }
[[ -f "$BASE_CFG" ]]     || { err "нет конфига busybox: $BASE_CFG"; exit 1; }

# Удаляем старые симлинки sbase-box/ubase-box/busybox, не трогая скрипты и zsh.
clean_old_links() {
    local bindir="$1"
    rm -f "$bindir/sbase-box" "$bindir/ubase-box"
    find "$bindir" -maxdepth 1 -type l | while IFS= read -r l; do
        target="$(readlink "$l" || true)"
        case "$target" in
            sbase-box|ubase-box|busybox|/bin/busybox) rm -f "$l" ;;
        esac
    done
}

# Создаём симлинки на busybox из файла со списком путей (busybox.links).
install_links() {
    local links_file="$1"
    local bindir="$2"
    local count=0
    while IFS= read -r entry; do
        [[ -n "$entry" ]] || continue
        local name="${entry##*/}"
        [[ -n "$name" ]] || continue
        # Не затираем наш init (/sbin/init) и шелл zsh (/bin/sh -> zsh).
        case "$name" in
            init|linuxrc|busybox|sh|zsh) continue ;;
        esac
        # Не затираем уже существующие реальные бинарники/скрипты (btop, обёртки и т.п.).
        if [[ -e "$bindir/$name" && ! -L "$bindir/$name" ]]; then
            continue
        fi
        ln -sf busybox "$bindir/$name"
        count=$((count + 1))
    done < "$links_file"
    ok "установлено симлинков busybox в $bindir: $count"
}

if [[ "$TARGET_KERNEL" == "freebsd" ]]; then
    WORK="$ROOT/Сборка/obj-freebsd/busybox"
    ROOTFS_DIR="$ROOT/rootfs-freebsd"
    PORT_CFG="$PATCH_DIR/freebsd-port.config"

    [[ -d "$SYSROOT/usr/include" ]] || {
        err "нет FreeBSD sysroot: $SYSROOT — запусти Сборка/подготовить-freebsd-sysroot.sh"
        exit 1
    }
    [[ -f "$PORT_CFG" ]] || { err "нет $PORT_CFG"; exit 1; }

    info "busybox (FreeBSD): готовлю рабочую копию $WORK…"
    rm -rf "$WORK"
    mkdir -p "$(dirname "$WORK")"
    cp -a "$SRC" "$WORK"
    rm -rf "$WORK/.git"

    # Автоматически применяем официальные патчи порта FreeBSD sysutils/busybox.
    info "busybox (FreeBSD): применяю официальные патчи FreeBSD ports…"
    for p in "$PATCH_DIR"/patch-*; do
        [[ -f "$p" ]] || continue
        patch -d "$WORK" -p0 -N --batch < "$p" >/dev/null
    done

    # Штатный post-patch из Makefile порта sysutils/busybox:
    # в FreeBSD <alloca.h> и <malloc.h> заменены стандартным <stdlib.h>.
    find "$WORK" -name '*.c' -print0 | xargs -0 sed -i \
        -e 's|<alloca\.h>|<stdlib.h>|g' \
        -e 's|<malloc\.h>|<stdlib.h>|g'

    # Генерируем .config для FreeBSD из нашего Сборка/busybox.config,
    # отключая только Linux-специфичные аплеты (по фильтру официального порта).
    python3 - "$BASE_CFG" "$PORT_CFG" "$WORK/.config" <<'PY'
import re, sys

base_text = open(sys.argv[1], encoding="utf-8").read()
port_text = open(sys.argv[2], encoding="utf-8").read()

# Включаем все опции из port_text, которые либо включены в нашем base_text,
# либо нужны для портабельности на FreeBSD.
port_enabled = set(re.findall(r'^CONFIG_([A-Z0-9_]+)=y$', port_text, re.M))
base_enabled = set(re.findall(r'^CONFIG_([A-Z0-9_]+)=y$', base_text, re.M))
port_disabled = set(re.findall(r'^# CONFIG_([A-Z0-9_]+) is not set$', port_text, re.M))

# Linux-only / несовместимые с FreeBSD опции отключаем по официальному порту;
# дополнительно выключаем статическую линковку и включаем USE_PORTABLE_CODE.
force_on = {"USE_PORTABLE_CODE", "INSTALL_NO_USR", "FEATURE_INSTALLER", "LONG_OPTS", "DESKTOP"}
force_off = {
    "STATIC", "PIE", "FEATURE_WTMP", "FEATURE_UTMP",
    # В FreeBSD нет /compat/linux/proc, эти утилиты берутся нативными из base.txz:
    "HALT", "POWEROFF", "REBOOT", "INIT", "LINUXRC",
}

out_lines = []
seen = set()
for line in port_text.splitlines():
    m_on = re.match(r'^CONFIG_([A-Z0-9_]+)=y$', line)
    m_off = re.match(r'^# CONFIG_([A-Z0-9_]+) is not set$', line)
    if m_on:
        k = m_on.group(1)
        seen.add(k)
        if k in force_off:
            out_lines.append(f"# CONFIG_{k} is not set")
        elif k in base_enabled or k in force_on or k.startswith("FEATURE_"):
            out_lines.append(line)
        else:
            out_lines.append(f"# CONFIG_{k} is not set")
    elif m_off:
        k = m_off.group(1)
        seen.add(k)
        if k in force_on:
            out_lines.append(f"CONFIG_{k}=y")
        else:
            out_lines.append(line)
    else:
        out_lines.append(line)

for k in sorted(force_on - seen):
    out_lines.append(f"CONFIG_{k}=y")

with open(sys.argv[3], "w", encoding="utf-8") as f:
    f.write("\n".join(out_lines) + "\n")
PY

    info "busybox (FreeBSD): кросс-компиляция (clang + lld)…"
    MAKE_BSD=(
        make -C "$WORK"
        HOSTCC=cc
        HOSTCXX=c++
        CC="$CROSS_DIR/x86_64-unknown-freebsd-gcc"
        LD="$CROSS_DIR/x86_64-unknown-freebsd-gcc"
        AR="$CROSS_DIR/x86_64-unknown-freebsd-ar"
        RANLIB="$CROSS_DIR/x86_64-unknown-freebsd-ranlib"
        STRIP="$CROSS_DIR/x86_64-unknown-freebsd-strip"
        NM=llvm-nm
        OBJCOPY=llvm-objcopy
        OBJDUMP=llvm-objdump
        CFLAGS="-O2 -Wno-error -D__BSD_VISIBLE=1"
        SKIP_STRIP=n
    )
    "${MAKE_BSD[@]}" oldconfig </dev/null >/dev/null || true
    "${MAKE_BSD[@]}" -j"$(nproc)" busybox busybox.links

    mkdir -p "$ROOTFS_DIR/bin"
    clean_old_links "$ROOTFS_DIR/bin"
    TARGET_KERNEL=freebsd FREEBSD_SYSROOT="$SYSROOT" \
        INSTALL_AS="/bin/busybox" "$ROOT/добавить_программу.sh" "$WORK/busybox"
    install_links "$WORK/busybox.links" "$ROOTFS_DIR/bin"
    ok "busybox собран для FreeBSD и установлен в $ROOTFS_DIR/bin"
else
    ROOTFS_DIR="$ROOT/rootfs"
    info "busybox (Linux): сборка по Сборка/busybox.config…"
    cp -f "$BASE_CFG" "$SRC/.config"
    make -C "$SRC" oldconfig </dev/null >/dev/null || true
    make -C "$SRC" -j"$(nproc)" busybox busybox.links

    mkdir -p "$ROOTFS_DIR/bin"
    clean_old_links "$ROOTFS_DIR/bin"
    INSTALL_AS="/bin/busybox" "$ROOT/добавить_программу.sh" "$SRC/busybox"
    install_links "$SRC/busybox.links" "$ROOTFS_DIR/bin"
    ok "busybox собран для Linux и установлен в $ROOTFS_DIR/bin"
fi

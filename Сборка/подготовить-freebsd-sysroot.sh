#!/usr/bin/env bash
#
# подготовить-freebsd-sysroot.sh — подготовить кросс-sysroot FreeBSD amd64
# в Сборка/sysroot-freebsd/ (в .gitignore):
#   1) скачивает официальный base.txz FreeBSD 15.2-RELEASE (заголовки, libc.so.7,
#      ld-elf.so.1, loader.efi, базовые системные утилиты mount/kldload/ifconfig/ps);
#   2) скачивает индекс pkg.freebsd.org/FreeBSD:15:amd64/latest/packagesite.pkg,
#      вычисляет транзитивный граф зависимостей для weston (wayland, libinput,
#      pixman, libxkbcommon, libudev-devd, libevdev, libmtdev, libdrm, mesa,
#      cairo, pango, fontconfig, freetype2, png, jpeg-turbo, webp, lcms2, seatd,
#      libepoll-shim, xkeyboard-config, dejavu) и распаковывает .pkg в sysroot;
#   3) переводит абсолютные симлинки внутри sysroot в относительные (чтобы
#      clang/lld не уходили в /lib хостового Linux);
#   4) генерирует meson cross-file (Сборка/sysroot-freebsd/meson-freebsd.ini).
#
# Идемпотентен: повторный запуск мгновенно завершается, если маркеры на месте.
# Пересобрать с нуля: rm -rf Сборка/sysroot-freebsd && Сборка/подготовить-freebsd-sysroot.sh
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SYSROOT="${FREEBSD_SYSROOT:-$ROOT/Сборка/sysroot-freebsd}"
CROSS_DIR="$ROOT/Сборка/кросс"

# Определяем целевой релиз FreeBSD: если FREEBSD_RELEASE не задан явно,
# автоматически берём самый свежий X.Y-RELEASE с download.freebsd.org
# (при отсутствии сети — откат к сохранённому .release или newvers.sh ядра).
detect_latest_release() {
    local latest=""
    latest="$(curl -fsSL --connect-timeout 3 --max-time 8 \
        https://download.freebsd.org/releases/amd64/ 2>/dev/null \
        | grep -oE '[0-9]+\.[0-9]+-RELEASE' | sort -uV | tail -n1 || true)"
    if [[ -n "$latest" ]]; then
        printf '%s' "$latest"
        return 0
    fi
    if [[ -f "$SYSROOT/.release" ]]; then
        cat "$SYSROOT/.release"
        return 0
    fi
    local newvers="$ROOT/Программы/ЯдроFreeBSD/sys/conf/newvers.sh"
    if [[ -f "$newvers" ]]; then
        local rev
        rev="$(sed -n 's/^REVISION="\([^"]*\)"/\1/p' "$newvers" | head -n1)"
        [[ -n "$rev" ]] && { printf '%s-RELEASE' "$rev"; return 0; }
    fi
    printf '15.2-RELEASE'
}

if [[ -z "${FREEBSD_RELEASE:-}" ]]; then
    FREEBSD_RELEASE="$(detect_latest_release)"
fi
FREEBSD_MAJOR="${FREEBSD_RELEASE%%.*}"
FREEBSD_MINOR="${FREEBSD_RELEASE#*.}"; FREEBSD_MINOR="${FREEBSD_MINOR%%-*}"
BASE_URL="${FREEBSD_BASE_URL:-https://download.freebsd.org/releases/amd64/$FREEBSD_RELEASE/base.txz}"
PKG_REPO="${FREEBSD_PKG_REPO:-https://pkg.freebsd.org/FreeBSD:${FREEBSD_MAJOR}:amd64/latest}"
KMODS_REPO="${FREEBSD_KMODS_REPO:-https://pkg.freebsd.org/FreeBSD:${FREEBSD_MAJOR}:amd64/kmods_latest_${FREEBSD_MINOR}}"

# Если вышел более новый релиз FreeBSD и .release устарел — сбрасываем маркеры,
# чтобы sysroot и kmods автоматически обновились под новый релиз.
mkdir -p "$SYSROOT"
if [[ -f "$SYSROOT/.release" ]]; then
    OLD_RELEASE="$(cat "$SYSROOT/.release")"
    if [[ "$OLD_RELEASE" != "$FREEBSD_RELEASE" ]]; then
        printf '\033[1;34m»\033[0m Обнаружен новый релиз FreeBSD: %s → %s, обновляю sysroot…\n' \
            "$OLD_RELEASE" "$FREEBSD_RELEASE"
        rm -f "$SYSROOT"/.base-ok "$SYSROOT"/.pkgs-ok "$SYSROOT"/.kmods-v2-ok \
              "$SYSROOT"/.libseat-builtin-ok "$SYSROOT/.cache/packagesite.yaml" \
              "$SYSROOT/.cache/kmods-packagesite.yaml"
    fi
fi
printf '%s\n' "$FREEBSD_RELEASE" > "$SYSROOT/.release"

# Набор FreeBSD-пакетов для сборки и работы weston (и всех его клиентов/рендеров).
# Транзитивные зависимости вычисляются автоматически по packagesite.yaml.
# mesa-dri (тянет ~2 ГБ llvm19) отключён по умолчанию — для сборки weston
# достаточно mesa-libs (EGL/GLESv2/GBM); для GPU-драйверов задай FREEBSD_WITH_MESA_DRI=1.
DEFAULT_PKGS=(
    wayland
    wayland-protocols
    libdisplay-info
    libffi
    expat
    evdev-proto
    libepoll-shim
    libinput
    libxkbcommon
    libudev-devd
    libevdev
    libmtdev
    pixman
    libdrm
    libglvnd
    mesa-libs
    cairo
    pango
    freetype2
    fontconfig
    png
    jpeg-turbo
    webp
    lcms2
    seatd
    xkeyboard-config
    dejavu
)
if [[ "${FREEBSD_WITH_MESA_DRI:-0}" == "1" ]]; then
    DEFAULT_PKGS+=(mesa-dri)
fi

info() { printf '\033[1;34m»\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m✓\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m✗\033[0m %s\n' "$*" >&2; }

for tool in curl tar xz zstd python3 clang ld.lld; do
    command -v "$tool" >/dev/null || {
        err "не найден '$tool' (нужен для кросс-сборки под FreeBSD)"
        exit 1
    }
done

mkdir -p "$SYSROOT" "$SYSROOT/.cache"

# ── 1. Базовый sysroot из base.txz ───────────────────────────────────────────
if [[ ! -f "$SYSROOT/.base-ok" ]]; then
    BASE_TXZ="$SYSROOT/.cache/base-${FREEBSD_RELEASE}.txz"
    if [[ ! -f "$BASE_TXZ" ]]; then
        info "Скачиваю FreeBSD ${FREEBSD_RELEASE} base.txz…"
        curl -fL --retry 3 -o "$BASE_TXZ.part" "$BASE_URL"
        mv "$BASE_TXZ.part" "$BASE_TXZ"
    fi
    info "Распаковываю base.txz в $SYSROOT…"
    # Без root: игнорируем смену владельца и специальные флаги; /var/empty имеет
    # права 0555/schg в архиве и мешает повторному удалению.
    tar -xJf "$BASE_TXZ" -C "$SYSROOT" \
        --no-same-owner --no-same-permissions \
        --exclude='./var/empty' \
        --exclude='./dev/*' \
        2>/dev/null || tar -xJf "$BASE_TXZ" -C "$SYSROOT" \
        --no-same-owner --no-same-permissions \
        --exclude='./var/empty'
    chmod -R u+w "$SYSROOT" 2>/dev/null || true
    touch "$SYSROOT/.base-ok"
    ok "base.txz распакован ($FREEBSD_RELEASE)"
else
    info "FreeBSD base sysroot уже готов ($SYSROOT)"
fi

# ── 2. FreeBSD .pkg-пакеты для weston (с транзитивными зависимостями) ────────
if [[ "${FREEBSD_SKIP_PKGS:-0}" != "1" && ! -f "$SYSROOT/.pkgs-ok" ]]; then
    SITE_PKG="$SYSROOT/.cache/packagesite.pkg"
    SITE_YAML="$SYSROOT/.cache/packagesite.yaml"
    if [[ ! -f "$SITE_YAML" ]]; then
        info "Скачиваю индекс пакетов FreeBSD ($PKG_REPO/packagesite.pkg)…"
        curl -fL --retry 3 -o "$SITE_PKG.part" "$PKG_REPO/packagesite.pkg"
        mv "$SITE_PKG.part" "$SITE_PKG"
        tar --zstd -xf "$SITE_PKG" -C "$SYSROOT/.cache" packagesite.yaml
    fi

    info "Вычисляю граф зависимостей FreeBSD-пакетов для weston…"
    PKG_LIST="$SYSROOT/.cache/pkg-urls.txt"
    python3 - "$SITE_YAML" "$PKG_LIST" "${FREEBSD_FULL_DEPS:-0}" "${DEFAULT_PKGS[@]}" <<'PY'
import json, sys
from collections import deque

site_yaml, out_path, full_deps, *roots = sys.argv[1:]
# Тяжёлые не-C-библиотечные зависимости (FreeBSD llvm19 ~2 ГБ, python312, py312-*),
# которые не нужны на Linux-хосте для кросс-сборки weston (только раздувают sysroot).
SKIP_PREFIXES = () if full_deps == "1" else (
    "llvm", "python", "py3", "perl", "spirv-llvm-translator", "lua",
)

by_name = {}
with open(site_yaml, "r", encoding="utf-8", errors="replace") as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        obj = json.loads(line)
        name = obj.get("name")
        if name:
            by_name[name] = obj

missing = [r for r in roots if r not in by_name]
if missing:
    print(f"ВНИМАНИЕ: пакеты не найдены в индексе FreeBSD: {', '.join(missing)}", file=sys.stderr)

seen = set()
order = []
q = deque([r for r in roots if r in by_name])
while q:
    cur = q.popleft()
    if cur in seen:
        continue
    if any(cur.startswith(p) for p in SKIP_PREFIXES):
        continue
    seen.add(cur)
    obj = by_name[cur]
    repopath = obj.get("repopath") or obj.get("path")
    if repopath:
        order.append((cur, repopath))
    deps = obj.get("deps") or {}
    for dep_name in deps.keys():
        if dep_name not in seen and dep_name in by_name:
            q.append(dep_name)

with open(out_path, "w", encoding="utf-8") as out:
    for name, repopath in order:
        out.write(f"{name}\t{repopath}\n")
print(f"Всего пакетов (с зависимостями): {len(order)}")
PY

    mkdir -p "$SYSROOT/.cache/pkgs"
    while IFS=$'\t' read -r pkg_name repopath; do
        [[ -n "$repopath" ]] || continue
        local_pkg="$SYSROOT/.cache/pkgs/$(basename "$repopath")"
        if [[ ! -f "$local_pkg" ]]; then
            printf '  ↓ %s\n' "$pkg_name"
            curl -fsSL --retry 3 -o "$local_pkg.part" "$PKG_REPO/$repopath"
            mv "$local_pkg.part" "$local_pkg"
        fi
        # Распаковываем только реальное дерево (/usr/...), пропуская метаданные +MANIFEST/+COMPACT_MANIFEST.
        tar --zstd -xf "$local_pkg" -C "$SYSROOT" \
            --no-same-owner --no-same-permissions \
            --exclude='+*' --exclude='./+*' 2>/dev/null || true
    done < "$PKG_LIST"
    chmod -R u+w "$SYSROOT" 2>/dev/null || true
    touch "$SYSROOT/.pkgs-ok"
    ok "FreeBSD .pkg-пакеты распакованы в $SYSROOT"
elif [[ "${FREEBSD_SKIP_PKGS:-0}" == "1" ]]; then
    info "Пропуск загрузки .pkg-пакетов (FREEBSD_SKIP_PKGS=1)"
else
    info "FreeBSD .pkg-пакеты уже установлены в $SYSROOT"
fi

# ── 2b. DRM-модули ядра FreeBSD (drm-612-kmod + прошивка Intel Tiger Lake) ────
# Берутся из kmods_latest_<minor> — собраны строго под ABI нашего релиза FreeBSD.
if [[ "${FREEBSD_SKIP_PKGS:-0}" != "1" && ! -f "$SYSROOT/.kmods-v2-ok" ]]; then
    KMODS_SITE="$SYSROOT/.cache/kmods-packagesite.yaml"
    if [[ ! -f "$KMODS_SITE" ]]; then
        info "Скачиваю индекс kmods FreeBSD ($KMODS_REPO/packagesite.pkg)…"
        curl -fL --retry 3 -o "$SYSROOT/.cache/kmods-packagesite.pkg.part" "$KMODS_REPO/packagesite.pkg"
        mv "$SYSROOT/.cache/kmods-packagesite.pkg.part" "$SYSROOT/.cache/kmods-packagesite.pkg"
        tar --zstd -xOf "$SYSROOT/.cache/kmods-packagesite.pkg" packagesite.yaml > "$KMODS_SITE.part"
        mv "$KMODS_SITE.part" "$KMODS_SITE"
    fi
    KMOD_PKGS="$(python3 - "$KMODS_SITE" <<'PY'
import json, re, sys

best_drm = None  # ((major, minor), name, repopath)
extras = []
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as f:
    for line in f:
        obj = json.loads(line)
        name = obj.get("name") or ""
        repopath = obj.get("repopath") or ""
        if not repopath:
            continue
        m = re.fullmatch(r"drm-(\d)(\d+)-kmod", name)
        if m:
            ver = (int(m.group(1)), int(m.group(2)))
            if best_drm is None or ver > best_drm[0]:
                best_drm = (ver, name, repopath)
        elif name == "gpu-firmware-intel-kmod-tigerlake":
            extras.append((name, repopath))

if best_drm:
    print(f"{best_drm[1]}\t{best_drm[2]}")
for name, repopath in extras:
    print(f"{name}\t{repopath}")
PY
)"
    while IFS=$'\t' read -r kname krepopath; do
        [[ -n "$krepopath" ]] || continue
        KPKG="$SYSROOT/.cache/pkgs/$(basename "$krepopath")"
        if [[ ! -f "$KPKG" ]]; then
            info "Скачиваю $kname…"
            curl -fsSL --retry 3 -o "$KPKG.part" "$KMODS_REPO/$krepopath"
            mv "$KPKG.part" "$KPKG"
        fi
        tar --zstd -xf "$KPKG" -C "$SYSROOT" \
            --no-same-owner --no-same-permissions \
            --exclude='+*' --exclude='./+*' 2>/dev/null || true
    done <<< "$KMOD_PKGS"
    touch "$SYSROOT/.kmods-v2-ok"
    ok "drm-612-kmod + прошивки GPU установлены в $SYSROOT/boot/modules"
fi

# ── 3. Переписываем абсолютные симлинки в sysroot на относительные ───────────
# Критично для кросс-линковки: /usr/lib/libm.so -> /lib/libm.so.5 иначе указывает
# на /lib хостового Linux вместо $SYSROOT/lib.
info "Нормализую абсолютные симлинки в $SYSROOT…"
python3 - "$SYSROOT" <<'PY'
import os, sys

sysroot = os.path.abspath(sys.argv[1])
fixed = 0
for dirpath, dirnames, filenames in os.walk(sysroot, followlinks=False):
    # Пропускаем .cache
    dirnames[:] = [d for d in dirnames if d != ".cache"]
    for name in filenames + dirnames:
        full = os.path.join(dirpath, name)
        if not os.path.islink(full):
            continue
        target = os.readlink(full)
        if not target.startswith("/"):
            continue
        abs_target = os.path.join(sysroot, target.lstrip("/"))
        rel_target = os.path.relpath(abs_target, dirpath)
        os.unlink(full)
        os.symlink(rel_target, full)
        fixed += 1
print(f"Нормализовано симлинков: {fixed}")
PY

# ── 4. Генерируем compat-заголовки (BSD-порт weston) и Meson cross-file ──────
# Минимальные шим-заголовки для Linux-измов в weston (как в порте x11-wm/weston),
# без правки исходников субмодуля Программы/weston:
#   • values.h          → limits.h + float.h (libweston/input.c)
#   • linux/ioctl.h     → sys/ioccom.h (_IO/_IOR/_IOW/_IOWR)
#   • linux/types.h     → stdint.h (__u32/__u64/__s32/__s64)
COMPAT_INC="$SYSROOT/usr/local/include/compat-freebsd"
mkdir -p "$COMPAT_INC/linux"
cat > "$COMPAT_INC/values.h" <<'H'
#pragma once
#include <limits.h>
#include <float.h>
H
cat > "$COMPAT_INC/pty.h" <<'H'
#pragma once
#include <sys/types.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <libutil.h>
H
cat > "$COMPAT_INC/linux/ioctl.h" <<'H'
#pragma once
#include <sys/ioccom.h>
H
cat > "$COMPAT_INC/linux/limits.h" <<'H'
#pragma once
#include <limits.h>
H
cat > "$COMPAT_INC/linux/vt.h" <<'H'
#pragma once
#include <sys/consio.h>
H
cat > "$COMPAT_INC/linux/dma-buf.h" <<'H'
#pragma once
#include <linux/types.h>
#include <linux/ioctl.h>
struct dma_buf_sync { __u64 flags; };
#define DMA_BUF_SYNC_READ      (1 << 0)
#define DMA_BUF_SYNC_WRITE     (2 << 0)
#define DMA_BUF_SYNC_RW        (DMA_BUF_SYNC_READ | DMA_BUF_SYNC_WRITE)
#define DMA_BUF_SYNC_START     (0 << 2)
#define DMA_BUF_SYNC_END       (1 << 2)
#define DMA_BUF_BASE           'b'
#define DMA_BUF_IOCTL_SYNC     _IOW(DMA_BUF_BASE, 0, struct dma_buf_sync)
H
cat > "$COMPAT_INC/linux/udmabuf.h" <<'H'
#pragma once
#include <linux/types.h>
#include <linux/ioctl.h>
#define UDMABUF_FLAGS_CLOEXEC  0x01
struct udmabuf_create { __u32 memfd; __u32 flags; __u64 offset; __u64 size; };
#define UDMABUF_CREATE         _IOW('u', 0x42, struct udmabuf_create)
H
cat > "$COMPAT_INC/linux/types.h" <<'H'
#pragma once
#include <stdint.h>
typedef uint8_t  __u8;
typedef uint16_t __u16;
typedef uint32_t __u32;
typedef uint64_t __u64;
typedef int8_t   __s8;
typedef int16_t  __s16;
typedef int32_t  __s32;
typedef int64_t  __s64;
H

# Создаём ASCII-симлинк в корне репозитория (.freebsd-sysroot → Сборка/sysroot-freebsd):
# pkgconf при экранировании путей портит кириллические UTF-8 байты («Сборка»),
# из-за чего meson падает с UnicodeDecodeError. Через ASCII-путь всё чисто.
ln -sfn "Сборка/sysroot-freebsd" "$ROOT/.freebsd-sysroot"
ASCII_SYSROOT="$ROOT/.freebsd-sysroot"
MESON_CROSS="$SYSROOT/meson-freebsd.ini"
cat > "$MESON_CROSS" <<EOF
[binaries]
c = '$CROSS_DIR/x86_64-unknown-freebsd-gcc'
cpp = '$CROSS_DIR/x86_64-unknown-freebsd-c++'
ar = '$CROSS_DIR/x86_64-unknown-freebsd-ar'
strip = '$CROSS_DIR/x86_64-unknown-freebsd-strip'
pkg-config = '$CROSS_DIR/x86_64-unknown-freebsd-pkg-config'
pkgconfig = '$CROSS_DIR/x86_64-unknown-freebsd-pkg-config'

[built-in options]
c_args = ['-I$ASCII_SYSROOT/usr/local/include/compat-freebsd', '-I$ASCII_SYSROOT/usr/local/include', '-I$ASCII_SYSROOT/usr/local/include/libepoll-shim', '-Dprogram_invocation_short_name=getprogname()', '-DETIME=ETIMEDOUT', '-DCLOCK_MONOTONIC_RAW=CLOCK_MONOTONIC']
cpp_args = ['-I$ASCII_SYSROOT/usr/local/include/compat-freebsd', '-I$ASCII_SYSROOT/usr/local/include', '-I$ASCII_SYSROOT/usr/local/include/libepoll-shim', '-Dprogram_invocation_short_name=getprogname()', '-DETIME=ETIMEDOUT', '-DCLOCK_MONOTONIC_RAW=CLOCK_MONOTONIC']
c_link_args = ['-L$ASCII_SYSROOT/usr/local/lib', '-lepoll-shim', '-lutil', '-Wl,-rpath-link,$ASCII_SYSROOT/usr/local/lib:$ASCII_SYSROOT/usr/lib:$ASCII_SYSROOT/lib']
cpp_link_args = ['-L$ASCII_SYSROOT/usr/local/lib', '-lepoll-shim', '-lutil', '-Wl,-rpath-link,$ASCII_SYSROOT/usr/local/lib:$ASCII_SYSROOT/usr/lib:$ASCII_SYSROOT/lib']

[properties]
sys_root = '$ASCII_SYSROOT'
pkg_config_libdir = '$ASCII_SYSROOT/usr/local/libdata/pkgconfig:$ASCII_SYSROOT/usr/local/share/pkgconfig:$ASCII_SYSROOT/usr/libdata/pkgconfig'
needs_exe_wrapper = true

[host_machine]
system = 'freebsd'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
EOF
ok "Meson cross-file: $MESON_CROSS"

# ── 5. Пересобираем libseat с builtin-бэкендом (без демона seatd, как на Linux) ─
# В официальном .pkg FreeBSD libseat собран с -Dlibseat-builtin=disabled, поэтому
# weston с LIBSEAT_BACKEND=builtin падал («No backend matched name 'builtin'»).
# Собираем только libseat.so.1 из исходников seatd 0.9.3 с builtin=enabled,
# чтобы userspace на FreeBSD был идентичен Linux (без фонового демона seatd).
SEATD_VER="0.9.3"
if [[ "${FREEBSD_SKIP_PKGS:-0}" != "1" && ! -f "$SYSROOT/.libseat-builtin-ok" ]]; then
    SEATD_TGZ="$SYSROOT/.cache/seatd-${SEATD_VER}.tar.gz"
    if [[ ! -f "$SEATD_TGZ" ]]; then
        info "Скачиваю исходники seatd ${SEATD_VER} (для libseat builtin-бэкенда)…"
        curl -fsSL --retry 3 -o "$SEATD_TGZ.part" \
            "https://github.com/kennylevinsen/seatd/archive/refs/tags/${SEATD_VER}.tar.gz"
        mv "$SEATD_TGZ.part" "$SEATD_TGZ"
    fi
    SEATD_TMP="$(mktemp -d)"
    trap 'rm -rf "$SEATD_TMP"' EXIT
    tar -xzf "$SEATD_TGZ" -C "$SEATD_TMP"
    SEATD_SRC="$SEATD_TMP/seatd-${SEATD_VER}"
    SEATD_BUILD="$SEATD_TMP/build"
    info "Кросс-компилирую libseat ${SEATD_VER} (-Dlibseat-builtin=enabled) под FreeBSD…"
    meson setup "$SEATD_BUILD" "$SEATD_SRC" \
        --cross-file="$MESON_CROSS" \
        --prefix=/usr/local \
        -Dlibdir=lib \
        -Dbuildtype=release \
        -Dstrip=true \
        -Db_lundef=false \
        -Dlibseat-builtin=enabled \
        -Dlibseat-seatd=enabled \
        -Dlibseat-logind=disabled \
        -Dserver=disabled \
        -Dexamples=disabled \
        -Dman-pages=disabled
    ninja -C "$SEATD_BUILD"
    DESTDIR="$SYSROOT" ninja -C "$SEATD_BUILD" install
    if [[ -f "$SYSROOT/usr/local/lib/pkgconfig/libseat.pc" ]]; then
        mkdir -p "$SYSROOT/usr/local/libdata/pkgconfig"
        cp -f "$SYSROOT/usr/local/lib/pkgconfig/libseat.pc" \
              "$SYSROOT/usr/local/libdata/pkgconfig/libseat.pc"
    fi
    rm -rf "$SEATD_TMP"
    trap - EXIT
    # Сносим старую libseat.so из rootfs-freebsd, чтобы добавить_программу.sh подхватил новую.
    rm -f "$ROOT/rootfs-freebsd/lib"/libseat.so* \
          "$ROOT/rootfs-freebsd/usr/local/lib"/libseat.so* \
          "$ROOT/rootfs-freebsd/usr/local/bin/seatd"
    touch "$SYSROOT/.libseat-builtin-ok"
    ok "libseat ${SEATD_VER} (builtin=enabled) установлен в $SYSROOT/usr/local/lib"
fi

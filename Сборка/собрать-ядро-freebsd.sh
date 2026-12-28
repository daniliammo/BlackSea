#!/usr/bin/env bash
#
# собрать-ядро-freebsd.sh — кросс-сборка ядра FreeBSD amd64 из субмодуля
# Программы/ЯдроFreeBSD (freebsd-src) прямо на Linux-хосте через штатный
# tools/build/make.py (clang + ld.lld, авто-бутстрап bmake).
#
# Концепция как в Linux: БЕЗ initramfs (MD_ROOT не используется), ядро
# напрямую монтирует корневой раздел UFS2 и запускает /sbin/init.
# Результат:
#   boot-freebsd/kernel      — собранное ядро FreeBSD (BLACKSEA)
#   boot-freebsd/loader.efi  — UEFI-загрузчик из sysroot-freebsd/boot/loader.efi
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/Программы/ЯдроFreeBSD"
OBJ_DIR="${FREEBSD_OBJ_DIR:-$ROOT/Сборка/obj-freebsd}"
SYSROOT="${FREEBSD_SYSROOT:-$ROOT/Сборка/sysroot-freebsd}"
OUT_DIR="$ROOT/boot-freebsd"
CONF_SRC="$ROOT/Сборка/ядро-freebsd.conf"
CONF_NAME="BLACKSEA"
TOOLS_ONLY=0
LOADER_ONLY=0
[[ "${1:-}" == "--tools-only" ]] && TOOLS_ONLY=1
[[ "${1:-}" == "--loader-only" ]] && LOADER_ONLY=1

info() { printf '\033[1;34m»\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m✓\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m✗\033[0m %s\n' "$*" >&2; }

[[ -f "$SRC/tools/build/make.py" ]] || {
    err "нет исходников FreeBSD: $SRC (субмодуль Программы/ЯдроFreeBSD не инициализирован?)"
    exit 1
}
[[ -f "$CONF_SRC" ]] || { err "нет конфига ядра: $CONF_SRC"; exit 1; }

# Синхронизируем ветку исходников ядра с актуальным релизом из sysroot/.release
# (чтобы ядро и kmods всегда были одной, самой свежей релизной версии FreeBSD).
if [[ -f "$SYSROOT/.release" && -f "$SRC/sys/conf/newvers.sh" ]]; then
    TARGET_REL="$(cat "$SYSROOT/.release")"
    TARGET_XY="${TARGET_REL%%-*}"
    CUR_XY="$(sed -n 's/^REVISION="\([^"]*\)"/\1/p' "$SRC/sys/conf/newvers.sh" | head -n1)"
    if [[ -n "$TARGET_XY" && "$CUR_XY" != "$TARGET_XY" ]]; then
        info "Обновляю исходники ЯдроFreeBSD: $CUR_XY → releng/$TARGET_XY (shallow)…"
        git -C "$SRC" fetch --depth 1 origin "releng/$TARGET_XY" && \
            git -C "$SRC" checkout --detach FETCH_HEAD
    fi
fi

for tool in python3 clang clang++ clang-cpp ld.lld; do
    command -v "$tool" >/dev/null || {
        err "не найден '$tool' (для кросс-сборки ядра FreeBSD нужны clang + lld + python3)"
        exit 1
    }
done

mkdir -p "$OBJ_DIR" "$OUT_DIR"

# bmake портит многобайтные UTF-8 байты кириллицы («Сборка», «Программы/ЯдроFreeBSD»)
# при экранировании PATH= → используем ASCII-симлинки в корне репозитория.
ln -sfn "Программы/ЯдроFreeBSD" "$ROOT/.freebsd-src"
ln -sfn "Сборка/obj-freebsd" "$ROOT/.freebsd-obj"
ASCII_SRC="$ROOT/.freebsd-src"
ASCII_OBJ="$ROOT/.freebsd-obj"

# Конфиг кладём во временную копию в sys/amd64/conf/BLACKSEA и убираем по EXIT,
# чтобы субмодуль Программы/ЯдроFreeBSD оставался чистым в git.
CONF_DST="$ASCII_SRC/sys/amd64/conf/$CONF_NAME"
cleanup() { rm -f "$CONF_DST"; }
trap cleanup EXIT
cp "$CONF_SRC" "$CONF_DST"

# Обёртки для хостовых компиляторов (bootstrap-tools на свежем Linux/glibc 2.43):
#   • CC: в glibc 2.43 C23 strchr/strstr возвращают `const char *` → отключаем
#     -Werror=incompatible-pointer-types-discards-qualifiers на upstream-утилитах;
#   • CXX: в glibc 2.43 bits/struct_mutex.h использует поле `short __unused;`,
#     а cross-build/include/linux/sys/cdefs.h определяет `#define __unused ...` →
#     прединклюд <bits/thread-shared-types.h> ДО cdefs.h снимает конфликт.
HOST_CC_WRAP="$ASCII_OBJ/host-clang.sh"
cat > "$HOST_CC_WRAP" <<EOF
#!/bin/sh
exec "$(command -v clang)" "\$@" -Wno-error=incompatible-pointer-types-discards-qualifiers
EOF
chmod +x "$HOST_CC_WRAP"

HOST_CXX_WRAP="$ASCII_OBJ/host-clangxx.sh"
cat > "$HOST_CXX_WRAP" <<EOF
#!/bin/sh
exec "$(command -v clang++)" -include bits/thread-shared-types.h "\$@"
EOF
chmod +x "$HOST_CXX_WRAP"

MAKE_PY=(
    env MAKEOBJDIRPREFIX="$ASCII_OBJ"
    CC="$HOST_CC_WRAP"
    CXX="$HOST_CXX_WRAP"
    python3 "$ASCII_SRC/tools/build/make.py"
    --host-compiler-type=clang
    --cross-bindir="$(dirname "$(command -v clang)")"
    --no-clean
    TARGET=amd64
    TARGET_ARCH=amd64
    BUILD_WITH_STRICT_TMPPATH=0
    XAR="$(command -v ar)"
    XNM="$(command -v nm)"
    XOBJCOPY="$(command -v objcopy)"
    XSIZE="$(command -v size)"
    XSTRINGS="$(command -v strings)"
    XSTRIPBIN="$(command -v strip)"
    -DWITH_DISK_IMAGE_TOOLS_BOOTSTRAP
    -DWITHOUT_WERROR
    -DWITHOUT_SYSTEM_COMPILER
    -DWITHOUT_SYSTEM_LINKER
    -DWITHOUT_CROSS_COMPILER
    -DWITHOUT_CLANG
    -DWITHOUT_CLANG_BOOTSTRAP
    -DWITHOUT_LLD
    -DWITHOUT_LLD_BOOTSTRAP
    -DWITHOUT_LLDB
    -DWITHOUT_LLVM_BINUTILS
    -DWITHOUT_BOOT
)

info "FreeBSD: bootstrap-tools (бутстрап bmake, config, mtree, mkimg, dtc)…"
"${MAKE_PY[@]}" -j"$(nproc)" _worldtmp
"${MAKE_PY[@]}" -j"$(nproc)" _legacy

# bmake портит кириллицу в ${WORLDTMP}/legacy/bin при формировании PATH, поэтому
# пробрасываем этот каталог через ASCII-симлинк .freebsd-tools в PATH заранее.
LEGACY_BIN="$(find "$OBJ_DIR" -path '*/amd64.amd64/tmp/legacy/bin' -type d 2>/dev/null | head -n1)"
if [[ -n "$LEGACY_BIN" ]]; then
    ln -sfn "$LEGACY_BIN" "$ROOT/.freebsd-tools"
    export PATH="$ROOT/.freebsd-tools:$PATH"
fi

"${MAKE_PY[@]}" -j"$(nproc)" _bootstrap-tools

# Обновляем симлинк после _bootstrap-tools (на случай первого прогона).
LEGACY_BIN="$(find "$OBJ_DIR" -path '*/amd64.amd64/tmp/legacy/bin' -type d 2>/dev/null | head -n1)"
if [[ -n "$LEGACY_BIN" ]]; then
    ln -sfn "$LEGACY_BIN" "$ROOT/.freebsd-tools"
    export PATH="$ROOT/.freebsd-tools:$PATH"
fi

# Сохраняем makefs и mkimg в sysroot/.host-tools/, чтобы сборка образа с --no-kernel
# работала даже после очистки Сборка/obj-freebsd.
mkdir -p "$SYSROOT/.host-tools"
for t in makefs mkimg; do
    tb="$(find "$OBJ_DIR" -name "$t" -type f -executable 2>/dev/null | head -n1)"
    [[ -n "$tb" ]] && cp -f "$tb" "$SYSROOT/.host-tools/$t"
done

if [[ "$TOOLS_ONLY" == "1" ]]; then
    ok "Инструменты образа (makefs, mkimg) собраны в $SYSROOT/.host-tools"
    exit 0
fi

# ── Сборка loader.efi с BearSSL + LOADER_VERIEXEC + LOADER_EFI_SECUREBOOT ────
# Загрузчик проверяет криптографическую подпись /boot/manifest.sig (наш ключ
# из UEFI db И/ИЛИ вшитый trust anchor db.crt) и SHA-256 ядра/модулей/lua-скриптов.
build_loader_efi() {
    local sign_sh="$ROOT/Сборка/подписать_ядро.sh"
    local db_crt="$ROOT/Сборка/ключи-secureboot/db.crt"
    if [[ "${SECUREBOOT:-1}" != "0" && -x "$sign_sh" ]]; then
        "$sign_sh" --keys >/dev/null || true
    fi
    if [[ ! -f "$db_crt" || ! -d "$SYSROOT/usr/include" ]]; then
        if [[ -f "$SYSROOT/boot/loader.efi" ]]; then
            cp -f "$SYSROOT/boot/loader.efi" "$OUT_DIR/loader.efi"
            chmod 0644 "$OUT_DIR/loader.efi"
            ok "boot-freebsd/loader.efi (штатный без veriexec — нет ключей или sysroot)"
        fi
        return 0
    fi

    ln -sfn "Сборка/sysroot-freebsd" "$ROOT/.freebsd-sysroot"
    local real_src bmake_bin loader_obj objtop_real ta_dir
    real_src="$(realpath "$ASCII_SRC")"
    bmake_bin="$ASCII_OBJ/bmake-install/bin/bmake"
    loader_obj="$ASCII_OBJ/loader-veriexec"
    objtop_real="$loader_obj$real_src"
    ta_dir="$loader_obj/ta"
    mkdir -p "$ta_dir"
    cp -f "$db_crt" "$ta_dir/ta_sig.pem"

    # В FreeBSD libsecureboot/Makefile.inc вызывает утилиту sha256 (на Linux — sha256sum).
    cat > "$ta_dir/sha256" <<'SH'
#!/bin/sh
sha256sum | awk '{print $1}'
SH
    chmod +x "$ta_dir/sha256"

    info "FreeBSD: собираю loader.efi (BearSSL + LOADER_VERIEXEC + LOADER_EFI_SECUREBOOT)…"
    local loader_make=(
        env PATH="$ta_dir:$ROOT/.freebsd-tools:$PATH"
        "$bmake_bin"
        -m "$ASCII_SRC/share/mk"
        SRCTOP="$real_src"
        OBJTOP="$objtop_real"
        MAKEOBJDIRPREFIX="$loader_obj"
        MACHINE=amd64 MACHINE_ARCH=amd64 MACHINE_CPUARCH=amd64
        TARGET=amd64 TARGET_ARCH=amd64
        CC="clang -target x86_64-unknown-freebsd15.2 --sysroot=$ROOT/.freebsd-sysroot"
        CXX="clang++ -target x86_64-unknown-freebsd15.2 --sysroot=$ROOT/.freebsd-sysroot"
        CPP="clang-cpp -target x86_64-unknown-freebsd15.2 --sysroot=$ROOT/.freebsd-sysroot"
        LD="$(command -v ld.lld)"
        AR="$(command -v ar)"
        RANLIB="$(command -v ranlib)"
        NM="$(command -v nm)"
        OBJCOPY="$(command -v objcopy)"
        EFI_OBJCOPY="$(command -v objcopy)"
        STRIPBIN="$(command -v strip)"
        X_COMPILER_TYPE=clang COMPILER_TYPE=clang COMPILER_VERSION=210108
        COMPILER_FEATURES="c++11 c++14 c++17 c++20 retpoline"
        LINKER_TYPE=lld LINKER_VERSION=210108 LINKER_FREEBSD_VERSION=1502000
        LINKER_FEATURES="build-id ifunc filter retpoline"
        SYSROOT="$ROOT/.freebsd-sysroot"
        NO_WERROR=1 MK_WERROR=no
        MK_BEARSSL=yes
        MK_LOADER_VERIEXEC=yes
        MK_LOADER_EFI_SECUREBOOT=yes
        MK_LOADER_VERIEXEC_VECTX=yes
        MK_LOADER_ZFS=no MK_FORTH=no MK_LOADER_LUA=yes MK_FDT=no
        MK_SSP=no MK_CTF=no MK_DEBUG_FILES=no
        TRUST_ANCHORS="$ta_dir/ta_sig.pem"
        VE_SIGNATURE_EXT_LIST=sig
        VE_HASH_LIST=SHA256
        VE_SELF_TESTS=no
        VE_HASH_KAT_STR_INPUT="printf %s"
        VE_HASH_KAT_STR="ok"
        BUILD_UTC="$(date +%s)"
        VE_VERBOSE_DEFAULT=2
    )
    for d in stand/libsa stand/liblua stand/efi/libefi stand/efi/loader_lua; do
        "${loader_make[@]}" -C "$real_src/$d" -j"$(nproc)" obj >/dev/null
        "${loader_make[@]}" -C "$real_src/$d" -j"$(nproc)" all >/dev/null
    done
    local built_efi
    built_efi="$(find "$loader_obj" -name 'loader_lua.efi' -type f 2>/dev/null | head -n1)"
    if [[ -z "$built_efi" || ! -f "$built_efi" ]]; then
        err "не найден собранный loader_lua.efi в $loader_obj"
        exit 1
    fi
    cp -f "$built_efi" "$OUT_DIR/loader.efi"
    chmod 0644 "$OUT_DIR/loader.efi"
    ok "boot-freebsd/loader.efi с проверкой подписи ($(du -h "$OUT_DIR/loader.efi" | cut -f1))"
}

if [[ "$LOADER_ONLY" == "1" ]]; then
    build_loader_efi
    exit 0
fi

info "FreeBSD: buildkernel (KERNCONF=$CONF_NAME, MODULES_OVERRIDE=linuxkpi_video, без initramfs)…"
"${MAKE_PY[@]}" -j"$(nproc)" buildkernel KERNCONF="$CONF_NAME" MODULES_OVERRIDE="linuxkpi_video"

# Находим собранный kernel внутри MAKEOBJDIRPREFIX (используем реальный $OBJ_DIR,
# т.к. find не заходит в симлинк $ASCII_OBJ без слэша).
BUILT_KERNEL="$(find "$OBJ_DIR" -path "*/sys/$CONF_NAME/kernel" -type f 2>/dev/null | head -n1)"
if [[ -z "$BUILT_KERNEL" || ! -f "$BUILT_KERNEL" ]]; then
    err "не найден собранный kernel в $OBJ_DIR"
    exit 1
fi

cp -f "$BUILT_KERNEL" "$OUT_DIR/kernel"
chmod 0755 "$OUT_DIR/kernel"
ok "boot-freebsd/kernel ($(du -h "$OUT_DIR/kernel" | cut -f1))"

# linuxkpi_video.ko не имеет опции статической вшивки в sys/conf/files,
# но нужен для drm.ko/i915kms.ko/amdgpu.ko — копируем рядом с kernel.
BUILT_LKPI_VID="$(find "$OBJ_DIR" -path "*/sys/$CONF_NAME/modules/*/linuxkpi_video.ko" -type f 2>/dev/null | head -n1)"
if [[ -n "$BUILT_LKPI_VID" && -f "$BUILT_LKPI_VID" ]]; then
    cp -f "$BUILT_LKPI_VID" "$OUT_DIR/linuxkpi_video.ko"
    chmod 0644 "$OUT_DIR/linuxkpi_video.ko"
    ok "boot-freebsd/linuxkpi_video.ko ($(du -h "$OUT_DIR/linuxkpi_video.ko" | cut -f1))"
fi

# Загрузчик loader.efi с проверкой подписи ядра и модулей (BearSSL + veriexec).
build_loader_efi

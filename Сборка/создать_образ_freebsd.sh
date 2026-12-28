#!/usr/bin/env bash
#
# создать_образ_freebsd.sh — собрать загрузочный GPT/UEFI-образ ОС «Чёрное Море»
# на ядре FreeBSD (БЕЗ initramfs, как в Linux-версии):
#   • Раздел 1 (ESP, FAT32, >=65525 кластеров): EFI/BOOT/BOOTX64.EFI = loader.efi
#     (подписанный sbsign при наличии ключей Secure Boot);
#   • Раздел 2 (UFS2, GPT-метка ROOTFS): rootfs-freebsd/ + /boot/kernel/kernel +
#     минимальные FreeBSD-утилиты ядра (mount, umount, kldload, ifconfig, ps,
#     dmesg, devd, ld-elf.so.1, libc.so.7) из sysroot-freebsd.
#
# Работает на Linux без sudo и без поддержки UFS в ядре Linux, используя makefs
# (из системы или собранный kernel-toolchain в Сборка/obj-freebsd/) + mkfs.vfat/
# mtools (или mkimg).
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BOOT_DIR="$ROOT/boot-freebsd"
ROOTFS_DIR="$ROOT/rootfs-freebsd"
SYSROOT="${FREEBSD_SYSROOT:-$ROOT/Сборка/sysroot-freebsd}"
OBJ_DIR="${FREEBSD_OBJ_DIR:-$ROOT/Сборка/obj-freebsd}"
OUTPUT_IMG="ОбразыДляЗагрузки/ОСЧерноеМоре-freebsd.img"
KERNEL_FILE="$BOOT_DIR/kernel"
LOADER_FILE="$BOOT_DIR/loader.efi"
KEYS_DIR="$ROOT/Сборка/ключи-secureboot"

info() { printf '\033[1;34m»\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m✓\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m✗\033[0m %s\n' "$*" >&2; }

# Если boot-freebsd/loader.efi отсутствует или это штатный загрузчик без veriexec
# (нет строки 'Verified %s signed by %s'), собираем наш loader.efi с BearSSL + veriexec.
if [[ "${SECUREBOOT:-1}" != "0" ]]; then
    if [[ ! -f "$LOADER_FILE" ]] || ! grep -qaF 'Verified %s signed by %s' "$LOADER_FILE" 2>/dev/null; then
        if [[ -x "$ROOT/Сборка/собрать-ядро-freebsd.sh" ]]; then
            info "Собираю loader.efi с проверкой подписи (BearSSL + LOADER_VERIEXEC)…"
            "$ROOT/Сборка/собрать-ядро-freebsd.sh" --loader-only
        fi
    fi
fi
# Фолбэк (например, при SECUREBOOT=0): берём штатный loader.efi из sysroot.
if [[ ! -f "$LOADER_FILE" && -f "$SYSROOT/boot/loader.efi" ]]; then
    mkdir -p "$BOOT_DIR"
    cp -f "$SYSROOT/boot/loader.efi" "$LOADER_FILE"
fi

[[ -d "$ROOTFS_DIR" ]]  || { err "нет $ROOTFS_DIR"; exit 1; }
[[ -f "$KERNEL_FILE" ]] || { err "нет ядра FreeBSD: $KERNEL_FILE"; exit 1; }
[[ -f "$LOADER_FILE" ]] || { err "нет загрузчика FreeBSD: $LOADER_FILE"; exit 1; }

# ── Досев минимальной базы FreeBSD (рантайм-загрузчик + системные утилиты) ───
# В отличие от Linux (где системные утилиты даёт ubase), во FreeBSD mount/
# umount/kldload/ifconfig/ps/dmesg/devd берутся из базового sysroot FreeBSD.
if [[ -d "$SYSROOT" ]]; then
    info "Досеваю рантайм-загрузчик и базовые утилиты ядра FreeBSD из $SYSROOT…"
    mkdir -p "$ROOTFS_DIR/libexec" "$ROOTFS_DIR/lib" "$ROOTFS_DIR/sbin" \
             "$ROOTFS_DIR/bin" "$ROOTFS_DIR/boot/kernel" "$ROOTFS_DIR/boot/defaults"

    # Скрипты загрузчика FreeBSD (loader.efi требует /boot/lua/loader.lua и
    # /boot/defaults/loader.conf, иначе падает в интерактивный OK-промпт).
    if [[ -d "$SYSROOT/boot/lua" ]]; then
        rm -rf "$ROOTFS_DIR/boot/lua"
        cp -a "$SYSROOT/boot/lua" "$ROOTFS_DIR/boot/lua"
    fi
    if [[ -d "$SYSROOT/boot/defaults" ]]; then
        rm -rf "$ROOTFS_DIR/boot/defaults"
        cp -a "$SYSROOT/boot/defaults" "$ROOTFS_DIR/boot/defaults"
    fi
    if [[ -f "$SYSROOT/boot/device.hints" ]]; then
        cp -f "$SYSROOT/boot/device.hints" "$ROOTFS_DIR/boot/device.hints"
    fi

    # База termcap для libtinfow/zsh (иначе Backspace/стрелки в консоли ломаются).
    if [[ -f "$SYSROOT/usr/share/misc/termcap.db" ]]; then
        mkdir -p "$ROOTFS_DIR/usr/share/misc"
        cp -f "$SYSROOT/usr/share/misc/termcap.db" "$ROOTFS_DIR/usr/share/misc/termcap.db"
        [[ -f "$SYSROOT/usr/share/misc/termcap" ]] && \
            cp -f "$SYSROOT/usr/share/misc/termcap" "$ROOTFS_DIR/usr/share/misc/termcap"
    fi

    # База пользователей/групп FreeBSD (libc читает /etc/pwd.db, без неё getpwuid/seatd -u root не работают)
    # и конфиг devd для libudev-devd/weston.
    for etc_f in passwd master.passwd pwd.db spwd.db group nsswitch.conf devd.conf; do
        if [[ -f "$SYSROOT/etc/$etc_f" ]]; then
            cp -f "$SYSROOT/etc/$etc_f" "$ROOTFS_DIR/etc/$etc_f"
        fi
    done
    chmod 0600 "$ROOTFS_DIR/etc/master.passwd" "$ROOTFS_DIR/etc/spwd.db" 2>/dev/null || true
    mkdir -p "$ROOTFS_DIR/etc/devd"

    # Динамический загрузчик FreeBSD.
    if [[ -f "$SYSROOT/libexec/ld-elf.so.1" ]]; then
        cp -L "$SYSROOT/libexec/ld-elf.so.1" "$ROOTFS_DIR/libexec/ld-elf.so.1"
        chmod 0755 "$ROOTFS_DIR/libexec/ld-elf.so.1"
    fi

    # Ядерные и системные утилиты FreeBSD + их .so-зависимости через добавить_программу.sh.
    # Для всех утилит, завязанных на ядро FreeBSD (sysctl/libkvm/nmount/сеть/диски/права),
    # кладём нативные бинарники из base.txz и снимаем конфликтующие симлинки busybox в /bin.
    FREEBSD_SYS_BINS=(
        /sbin/mount
        /sbin/mount_ufs
        /sbin/mount_tmpfs
        /sbin/mount_procfs
        /sbin/umount
        /sbin/kldload
        /sbin/kldunload
        /sbin/kldstat
        /sbin/ifconfig
        /sbin/route
        /sbin/sysctl
        /sbin/dmesg
        /sbin/devd
        /sbin/dhclient
        /sbin/dhclient-script
        /sbin/reboot
        /sbin/halt
        /sbin/poweroff
        /sbin/ping
        /sbin/ping6
        /sbin/gpart
        /sbin/fdisk
        /sbin/swapon
        /sbin/swapoff
        /sbin/newfs
        /sbin/newfs_msdos
        /sbin/fsck
        /sbin/fsck_ffs
        /bin/ps
        /bin/df
        /bin/pgrep
        /bin/pkill
        /bin/nproc
        /usr/bin/killall
        /usr/bin/top
        /usr/bin/vmstat
        /usr/bin/uptime
        /usr/bin/id
        /usr/bin/stat
        /usr/bin/clear
        /usr/bin/netstat
        /usr/bin/sockstat
        /usr/bin/fuser
        /usr/bin/ipcs
        /usr/bin/ipcrm
        /usr/bin/time
        /usr/bin/mt
        /usr/bin/beep
        /usr/bin/ldd
        /usr/bin/login
        /usr/bin/passwd
        /usr/bin/su
        /usr/bin/last
        /usr/bin/mesg
        /usr/bin/wall
        /usr/bin/w
        /usr/bin/who
        /usr/bin/users
        /usr/bin/less
        /usr/bin/vi
        /usr/sbin/arp
        /usr/sbin/iostat
        /usr/sbin/pw
        /usr/sbin/adduser
        /usr/sbin/fdformat
        /usr/sbin/pciconf
        /usr/sbin/usbconfig
        /usr/sbin/swapinfo
        /usr/sbin/watchdog
    )
    for rel in "${FREEBSD_SYS_BINS[@]}"; do
        src="$SYSROOT$rel"
        [[ -f "$src" ]] || continue
        bname="$(basename "$rel")"
        # Если нативная утилита ставится не в /bin, убираем одноимённый симлинк busybox
        # из /bin, чтобы PATH не перехватил Linux-/proc-версию из busybox.
        if [[ "$rel" != "/bin/$bname" && -L "$ROOTFS_DIR/bin/$bname" ]]; then
            rm -f "$ROOTFS_DIR/bin/$bname"
        fi
        if file -bL "$src" | grep -q 'ELF'; then
            TARGET_KERNEL=freebsd FREEBSD_SYSROOT="$SYSROOT" \
                INSTALL_AS="$rel" "$ROOT/добавить_программу.sh" "$src" >/dev/null
        else
            mkdir -p "$ROOTFS_DIR$(dirname "$rel")"
            cp -fL "$src" "$ROOTFS_DIR$rel"
            chmod 0755 "$ROOTFS_DIR$rel"
        fi
    done
    # Совместимые алиасы команд с Linux BusyBox + fsck_ufs → fsck_ffs (для fstab ufs):
    ln -sf busybox "$ROOTFS_DIR/bin/netcat"
    ln -sf /sbin/newfs_msdos "$ROOTFS_DIR/bin/mkfs.vfat"
    ln -sf /sbin/newfs_msdos "$ROOTFS_DIR/bin/mkdosfs"
    if [[ -x "$ROOTFS_DIR/sbin/fsck_ffs" ]]; then
        ln -sf fsck_ffs "$ROOTFS_DIR/sbin/fsck_ufs"
    fi

    # Модули ядра FreeBSD (DRM: i915kms, amdgpu, radeonkms, drm, ttm, dmabuf +
    # прошивки GPU) кладём в единый каталог /lib64/modules (kern.module_path).
    rm -rf "$ROOTFS_DIR/boot/modules" "$ROOTFS_DIR/boot/kernel/linuxkpi_video.ko"
    if [[ -d "$SYSROOT/boot/modules" ]] && compgen -G "$SYSROOT/boot/modules/*.ko" >/dev/null; then
        mkdir -p "$ROOTFS_DIR/lib64/modules"
        cp -f "$SYSROOT/boot/modules"/*.ko "$ROOTFS_DIR/lib64/modules/"
    fi

    # Конфиги/данные для weston:
    #   • xkeyboard-config-2 (+ симлинк X11/xkb -> ../xkeyboard-config-2) — без него libxkbcommon падает;
    #   • libinput/*.quirks — корректное поведение тачпадов и мышей;
    #   • fontconfig (fonts.conf из fonts.conf.sample) + базовые шрифты DejaVu для панели и weston-terminal.
    if [[ -d "$SYSROOT/usr/local/share/xkeyboard-config-2" && ! -d "$ROOTFS_DIR/usr/local/share/xkeyboard-config-2" ]]; then
        mkdir -p "$ROOTFS_DIR/usr/local/share"
        cp -a "$SYSROOT/usr/local/share/xkeyboard-config-2" "$ROOTFS_DIR/usr/local/share/"
    fi
    if [[ -e "$SYSROOT/usr/local/share/X11/xkb" && ! -e "$ROOTFS_DIR/usr/local/share/X11/xkb" ]]; then
        mkdir -p "$ROOTFS_DIR/usr/local/share/X11"
        cp -a "$SYSROOT/usr/local/share/X11/xkb" "$ROOTFS_DIR/usr/local/share/X11/"
    fi
    if [[ -d "$SYSROOT/usr/local/share/libinput" && ! -d "$ROOTFS_DIR/usr/local/share/libinput" ]]; then
        mkdir -p "$ROOTFS_DIR/usr/local/share"
        cp -a "$SYSROOT/usr/local/share/libinput" "$ROOTFS_DIR/usr/local/share/"
    fi
    if [[ -d "$SYSROOT/usr/local/etc/fonts" ]]; then
        mkdir -p "$ROOTFS_DIR/usr/local/etc"
        [[ -d "$ROOTFS_DIR/usr/local/etc/fonts" ]] || cp -a "$SYSROOT/usr/local/etc/fonts" "$ROOTFS_DIR/usr/local/etc/"
        if [[ ! -f "$ROOTFS_DIR/usr/local/etc/fonts/fonts.conf" && -f "$ROOTFS_DIR/usr/local/etc/fonts/fonts.conf.sample" ]]; then
            cp -f "$ROOTFS_DIR/usr/local/etc/fonts/fonts.conf.sample" "$ROOTFS_DIR/usr/local/etc/fonts/fonts.conf"
        fi
    fi
    if [[ -d "$SYSROOT/usr/local/share/fonts/dejavu" ]]; then
        mkdir -p "$ROOTFS_DIR/usr/local/share/fonts/dejavu"
        for ttf in DejaVuSans.ttf DejaVuSans-Bold.ttf DejaVuSansMono.ttf DejaVuSansMono-Bold.ttf; do
            [[ -f "$SYSROOT/usr/local/share/fonts/dejavu/$ttf" ]] && \
                cp -f "$SYSROOT/usr/local/share/fonts/dejavu/$ttf" "$ROOTFS_DIR/usr/local/share/fonts/dejavu/$ttf"
        done
    fi
fi

# Кладём ядро FreeBSD на штатное место в rootfs (/boot/kernel/kernel),
# а linuxkpi_video.ko — в /lib64/modules вместе с остальными модулями ядра.
mkdir -p "$ROOTFS_DIR/boot/kernel" "$ROOTFS_DIR/lib64/modules"
cp -f "$KERNEL_FILE" "$ROOTFS_DIR/boot/kernel/kernel"
chmod 0755 "$ROOTFS_DIR/boot/kernel/kernel"
if [[ -f "$ROOT/boot-freebsd/linuxkpi_video.ko" ]]; then
    cp -f "$ROOT/boot-freebsd/linuxkpi_video.ko" "$ROOTFS_DIR/lib64/modules/linuxkpi_video.ko"
    chmod 0644 "$ROOTFS_DIR/lib64/modules/linuxkpi_video.ko"
fi

# Генерируем и подписываем /boot/manifest (+ manifest.sig, manifest.certs) для
# проверки подписи ядра, модулей и lua-скриптов загрузчиком loader.efi (veriexec).
SIGN_SH="$ROOT/Сборка/подписать_ядро.sh"
if [[ "${SECUREBOOT:-1}" != "0" && -x "$SIGN_SH" ]]; then
    "$SIGN_SH" --manifest "$ROOTFS_DIR/boot"
fi

# ── Проверка загрузопригодности rootfs-freebsd ───────────────────────────────
INIT_BIN="$ROOTFS_DIR/sbin/init"
if [[ -L "$INIT_BIN" || ! -f "$INIT_BIN" ]] || ! file -b "$INIT_BIN" | grep -q 'ELF.*FreeBSD'; then
    err "rootfs-freebsd/sbin/init отсутствует или не FreeBSD ELF — систему нечем инициализировать."
    exit 1
fi
for f in libexec/ld-elf.so.1 lib/libc.so.7 bin/sh bin/zsh bin/busybox sbin/mount boot/kernel/kernel boot/lua/loader.lua usr/local/share/xkeyboard-config-2/rules/evdev; do
    [[ -e "$ROOTFS_DIR/$f" ]] || {
        err "в rootfs-freebsd нет '$f' — система не сможет загрузиться."
        exit 1
    }
done

# ── Поиск makefs (для создания UFS2-раздела на Linux без root и без модуля ufs)
find_tool() {
    local name="$1"
    if command -v "$name" >/dev/null 2>&1; then
        command -v "$name"
        return 0
    fi
    if [[ -x "$SYSROOT/.host-tools/$name" ]]; then
        printf '%s' "$SYSROOT/.host-tools/$name"
        return 0
    fi
    local found
    found="$(find "$OBJ_DIR" -name "$name" -type f -executable 2>/dev/null | head -n1)"
    if [[ -n "$found" ]]; then
        printf '%s' "$found"
        return 0
    fi
    return 1
}

MAKEFS="$(find_tool makefs || true)"
MKIMG="$(find_tool mkimg || true)"
if [[ -z "$MAKEFS" || -z "$MKIMG" ]]; then
    if [[ -x "$ROOT/Сборка/собрать-ядро-freebsd.sh" ]]; then
        info "makefs/mkimg не найдены (после очистки obj-freebsd) — бутстраплю инструменты образа…"
        "$ROOT/Сборка/собрать-ядро-freebsd.sh" --tools-only
        MAKEFS="$(find_tool makefs || true)"
        MKIMG="$(find_tool mkimg || true)"
    fi
fi
if [[ -z "$MAKEFS" ]]; then
    err "не найден makefs (нужен для создания UFS2-раздела FreeBSD на Linux)."
    err "Установи: sudo apt-get install -y makefs  (или собери ядро FreeBSD, которое бутстрапит makefs)."
    exit 1
fi

TMPDIR_IMG="$(mktemp -d)"
cleanup() { rm -rf "$TMPDIR_IMG"; }
trap cleanup EXIT

# ── 1. Собираем staging-дерево rootfs с пустыми точками монтирования ─────────
STAGE_ROOT="$TMPDIR_IMG/root"
cp -a "$ROOTFS_DIR" "$STAGE_ROOT"
mkdir -p "$STAGE_ROOT/dev" "$STAGE_ROOT/proc" "$STAGE_ROOT/run" \
         "$STAGE_ROOT/tmp" "$STAGE_ROOT/mnt" "$STAGE_ROOT/root" \
         "$STAGE_ROOT/home" "$STAGE_ROOT/var/run"
find "$STAGE_ROOT" -name '.gitkeep' -delete

# ── 2. Создаём UFS2-образ корня (makefs -t ffs -o version=2) ─────────────────
ROOTFS_BYTES=$(du -sb "$STAGE_ROOT" | cut -f1)
ROOTFS_MB=$(( (ROOTFS_BYTES / 1048576) + (ROOTFS_BYTES / 3145728) + 48 ))
UFS_IMG="$TMPDIR_IMG/rootfs.ufs"
info "Создаю UFS2-раздел (${ROOTFS_MB} MiB) через $MAKEFS…"
"$MAKEFS" -t ffs -o version=2,label=ROOTFS -s "${ROOTFS_MB}m" "$UFS_IMG" "$STAGE_ROOT"

# ── 3. Создаём FAT32 ESP-раздел (34 MiB >= 65525 кластеров, как в Linux) ─────
ESP_MB=34
ESP_IMG="$TMPDIR_IMG/esp.fat"
info "Создаю FAT32 ESP (${ESP_MB} MiB) с loader.efi…"
dd if=/dev/zero of="$ESP_IMG" bs=1M count="$ESP_MB" status=none
mkfs.vfat -F 32 -n "EFI" "$ESP_IMG" >/dev/null

# Подписываем loader.efi для Secure Boot (если доступны sbsign и ключи).
SIGN_SH="$ROOT/Сборка/подписать_ядро.sh"
EFI_BIN="$TMPDIR_IMG/BOOTX64.EFI"
if [[ "${SECUREBOOT:-1}" != "0" ]] && "$SIGN_SH" "$LOADER_FILE" "$EFI_BIN" 2>&1; then
    info "loader.efi подписан для Secure Boot."
else
    cp "$LOADER_FILE" "$EFI_BIN"
fi

if command -v mmd >/dev/null && command -v mcopy >/dev/null; then
    mmd -i "$ESP_IMG" ::/EFI ::/EFI/BOOT
    mcopy -i "$ESP_IMG" "$EFI_BIN" ::/EFI/BOOT/BOOTX64.EFI
    if [[ -f "$KEYS_DIR/db.der" ]]; then
        mmd -i "$ESP_IMG" ::/EFI/keys
        mcopy -i "$ESP_IMG" "$KEYS_DIR/db.der" "$KEYS_DIR/db.esl" ::/EFI/keys/
    fi
else
    # Fallback через sudo mount, если mtools не установлен.
    MNT_ESP="$TMPDIR_IMG/mnt_esp"
    mkdir -p "$MNT_ESP"
    sudo mount -o loop "$ESP_IMG" "$MNT_ESP"
    sudo mkdir -p "$MNT_ESP/EFI/BOOT"
    sudo cp "$EFI_BIN" "$MNT_ESP/EFI/BOOT/BOOTX64.EFI"
    if [[ -f "$KEYS_DIR/db.der" ]]; then
        sudo mkdir -p "$MNT_ESP/EFI/keys"
        sudo cp "$KEYS_DIR/db.der" "$KEYS_DIR/db.esl" "$MNT_ESP/EFI/keys/"
    fi
    sudo umount "$MNT_ESP"
fi

# ── 4. Склеиваем итоговый GPT-образ диска (ESP + UFS2 ROOTFS) ────────────────
mkdir -p "$(dirname "$OUTPUT_IMG")"
MKIMG="$(find_tool mkimg || true)"
if [[ -n "$MKIMG" ]]; then
    info "Собираю GPT-образ через $MKIMG…"
    "$MKIMG" -s gpt -f raw \
        -p "efi:=$ESP_IMG" \
        -p "freebsd-ufs/ROOTFS:=$UFS_IMG" \
        -o "$OUTPUT_IMG"
else
    # Сборка GPT-образа стандартными Linux-инструментами (parted/sgdisk/dd, без root!).
    info "Собираю GPT-образ через sgdisk + dd (без root)…"
    ESP_SECTORS=$(( ESP_MB * 2048 ))
    UFS_BYTES=$(stat -c%s "$UFS_IMG")
    UFS_SECTORS=$(( (UFS_BYTES + 511) / 512 ))
    START_ESP=2048
    START_UFS=$(( START_ESP + ESP_SECTORS ))
    # +2048 секторов в конце под резервную GPT-таблицу и выравнивание.
    TOTAL_SECTORS=$(( START_UFS + UFS_SECTORS + 2048 ))
    rm -f "$OUTPUT_IMG"
    truncate -s $(( TOTAL_SECTORS * 512 )) "$OUTPUT_IMG"
    sgdisk -o \
        -n 1:${START_ESP}:$(( START_ESP + ESP_SECTORS - 1 )) -t 1:ef00 -c 1:EFI \
        -n 2:${START_UFS}:$(( START_UFS + UFS_SECTORS - 1 )) -t 2:a503 -c 2:ROOTFS \
        "$OUTPUT_IMG" >/dev/null
    dd if="$ESP_IMG" of="$OUTPUT_IMG" bs=512 seek="$START_ESP" conv=notrunc status=none
    dd if="$UFS_IMG" of="$OUTPUT_IMG" bs=512 seek="$START_UFS" conv=notrunc status=none
fi

ok "ОБРАЗ FREEBSD СОЗДАН: $OUTPUT_IMG ($(du -h "$OUTPUT_IMG" | cut -f1))"

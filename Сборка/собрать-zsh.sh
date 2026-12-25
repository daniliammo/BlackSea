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

# 2. Конфигурация in-tree (все артефакты сборки покрыты .gitignore самого zsh):
#    монолитный бинарник без подгружаемых .so-модулей (--disable-dynamic — все
#    модули, включая zle, вкомпилены в сам zsh) и без лишних зависимостей
#    (gdbm/pcre/cap). Из внешних библиотек тянет только libtinfo/libm/libc.
if [[ ! -f "$SRC/Makefile" ]]; then
    info "Конфигурирую zsh…"
    (cd "$SRC" && ./configure \
        --prefix=/usr \
        --bindir=/bin \
        --enable-multibyte \
        --disable-dynamic \
        --disable-gdbm \
        --disable-pcre \
        --disable-cap)
fi

# 3. Сборка (только сам бинарник в Src/, документацию yodl не трогаем).
info "Собираю zsh…"
make -C "$SRC/Src" -j"$(nproc)" zsh

# 4. Установка в rootfs: /bin/zsh + зависимости в lib64 + симлинк /bin/sh → zsh.
info "Устанавливаю zsh и симлинк /bin/sh в rootfs…"
INSTALL_AS="/bin/zsh" "$ROOT/добавить_программу.sh" "$SRC/Src/zsh"
ln -sf zsh "$ROOT/rootfs/bin/sh"
info "готово: /bin/zsh и /bin/sh → zsh"

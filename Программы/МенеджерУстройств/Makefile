# hwmgr — легковесный менеджер устройств и модулей ядра (/lib64/modules)
# на чистом Konda (без локальных .h) для Linux и FreeBSD.

ТРАНСПИЛЯТОР = ../ТранспиляторКонда/Собранное/ТранспиляторКонда
ФРОНТЕНД = ../ТранспиляторКонда/сборка/вывод/сборка.elf
СТДЛИБ_КАТ = ../ТранспиляторКонда/stdlib
ИСТОЧНИК = основа.конда
МАНИФЕСТ = Konda.toml

TARGET_ARCH ?=

ifeq ($(TARGET_ARCH),)
TARGET = Собранное/hwmgr
else
TARGET = Собранное/hwmgr-$(TARGET_ARCH)
CROSS_STDLIB_DIR = $(abspath $(СТДЛИБ_КАТ)/вывод/$(TARGET_ARCH))
endif

all: $(TARGET)

ifeq ($(TARGET_ARCH),)
$(TARGET): $(ИСТОЧНИК) $(МАНИФЕСТ) Makefile
	mkdir -p Собранное
	KONDA_TRANSPILER="$(abspath $(ТРАНСПИЛЯТОР))" $(ФРОНТЕНД) $(МАНИФЕСТ) --пересобрать
	cp вывод/hwmgr.elf $(TARGET)
else
STDLIB_SRCS = $(СТДЛИБ_КАТ)/версия.конда $(СТДЛИБ_КАТ)/ос.конда $(СТДЛИБ_КАТ)/файл.конда \
              $(СТДЛИБ_КАТ)/поток.конда $(СТДЛИБ_КАТ)/путь.конда $(СТДЛИБ_КАТ)/срезы.конда \
              $(СТДЛИБ_КАТ)/строки.конда $(СТДЛИБ_КАТ)/хеш.конда

$(CROSS_STDLIB_DIR)/libkonda_std.so: $(STDLIB_SRCS) $(СТДЛИБ_КАТ)/конда_ио.h $(СТДЛИБ_КАТ)/конда_ос.h
	mkdir -p "$(CROSS_STDLIB_DIR)"
	"$(abspath $(ТРАНСПИЛЯТОР))" --библиотека --без-стандартной-библиотеки \
		--релиз --без-символов \
		--целевая-архитектура=$(TARGET_ARCH) --march=в1 \
		--имя=libkonda_std --вывод="$(CROSS_STDLIB_DIR)" \
		$(STDLIB_SRCS)

$(TARGET): $(ИСТОЧНИК) $(МАНИФЕСТ) Makefile $(CROSS_STDLIB_DIR)/libkonda_std.so
	mkdir -p Собранное "вывод/$(TARGET_ARCH)"
	KONDA_STDLIB="$(CROSS_STDLIB_DIR)" "$(abspath $(ТРАНСПИЛЯТОР))" \
		--релиз --без-символов \
		--целевая-архитектура=$(TARGET_ARCH) --аллокатор=libc --march=в1 \
		--имя=hwmgr --вывод="вывод/$(TARGET_ARCH)" $(ИСТОЧНИК)
	cp "вывод/$(TARGET_ARCH)/hwmgr.elf" "$(TARGET)"
endif

clean:
	rm -f Собранное/hwmgr Собранное/hwmgr-*
	rm -rf вывод

install: $(TARGET)
	install -D -m 755 $(TARGET) /sbin/hwmgr

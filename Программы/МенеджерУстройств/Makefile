# hwmgr — легковесный менеджер устройств и модулей ядра (/lib64/modules)
# на Konda для Linux и FreeBSD (coldplug + hotplug, 0% CPU в ожидании).

ТРАНСПИЛЯТОР = ../ТранспиляторКонда/Собранное/ТранспиляторКонда
ФРОНТЕНД = ../ТранспиляторКонда/сборка/вывод/сборка.elf
ИСТОЧНИК = основа.конда
ЗАГОЛОВОК = hw_os.h
МАНИФЕСТ = Konda.toml

TARGET_ARCH ?=

ifeq ($(TARGET_ARCH),)
TARGET = Собранное/hwmgr
else
TARGET = Собранное/hwmgr-$(TARGET_ARCH)
endif

all: $(TARGET)

ifeq ($(TARGET_ARCH),)
$(TARGET): $(ИСТОЧНИК) $(ЗАГОЛОВОК) $(МАНИФЕСТ) Makefile
	mkdir -p Собранное
	KONDA_TRANSPILER="$(abspath $(ТРАНСПИЛЯТОР))" $(ФРОНТЕНД) $(МАНИФЕСТ) --пересобрать
	cp вывод/hwmgr.elf $(TARGET)
else
$(TARGET): $(ИСТОЧНИК) $(ЗАГОЛОВОК) $(МАНИФЕСТ) Makefile
	mkdir -p Собранное "вывод/$(TARGET_ARCH)"
	"$(abspath $(ТРАНСПИЛЯТОР))" \
		--релиз --без-символов --без-стандартной-библиотеки \
		--целевая-архитектура=$(TARGET_ARCH) --аллокатор=libc --march=в1 \
		--имя=hwmgr --вывод="вывод/$(TARGET_ARCH)" $(ИСТОЧНИК)
	cp "вывод/$(TARGET_ARCH)/hwmgr.elf" "$(TARGET)"
endif

clean:
	rm -f Собранное/hwmgr Собранное/hwmgr-*
	rm -rf вывод

install: $(TARGET)
	install -D -m 755 $(TARGET) /sbin/hwmgr

/*
 * hw_os.h — L1: минимальный кросс-платформенный слой системных вызовов
 * для менеджера устройств hwmgr (ОС «Чёрное Море», Linux + FreeBSD).
 *
 * Принципы:
 *   • Все модули ядра живут в едином каталоге /lib64/modules.
 *   • Никаких фоновых аллокаций в куче и опросов (polling): только стековые
 *     буферы и блокирующее чтение из ядра (0% CPU в простое).
 *   • Coldplug: сканирование уже подключённых шин (/dev/pci на FreeBSD;
 *     /sys/bus/{pci,usb,hid}/devices на Linux) и загрузка драйверов.
 *   • Hotplug: /dev/devctl (или /var/run/devd.pipe) на FreeBSD;
 *     AF_NETLINK / NETLINK_KOBJECT_UEVENT на Linux.
 *   • Поддержка опционального файла правил /lib64/modules/hwmgr.rules:
 *       pci <vendor|*> <device|*> <class|*> <mod1,mod2,...>
 *       usb <vendor|*> <product|*> <mod1,mod2,...>
 */
#pragma once

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifdef __FreeBSD__
#include <sys/ioctl.h>
#include <sys/linker.h>
#include <sys/param.h>
#include <sys/pciio.h>
#include <sys/socket.h>
#include <sys/un.h>
#else
#include <dirent.h>
#include <fnmatch.h>
#include <linux/netlink.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#endif

#define HW_MODULES_DIR "/lib64/modules"
#define HW_RULES_FILE  "/lib64/modules/hwmgr.rules"

/* Регистрация обработчика сигнала БЕЗ SA_RESTART, чтобы SIGTERM/SIGINT
   мгновенно будили блокирующие read()/recv() с EINTR. */
static inline int hw_set_signal_handler(int sig, void (*handler)(int)) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    return sigaction(sig, &sa, NULL);
}

/* Разобрать hex-токен ("0x8086", "8086") или "*". Возвращает 1 при совпадении. */
static inline int hw_match_hex_token(const char *tok, unsigned long actual) {
    if (!tok || !tok[0])
        return 0;
    if (tok[0] == '*' && tok[1] == '\0')
        return 1;
    char *end = NULL;
    unsigned long want = strtoul(tok, &end, 16);
    if (!end || *end != '\0')
        return 0;
    return want == actual;
}

static inline int hw_load_module_single(const char *name, int verbose);

/* Загрузить список модулей через запятую ("mod1,mod2,..."). */
static inline int hw_load_module_list(const char *csv, int verbose) {
    int loaded = 0;
    const char *p = csv;
    while (p && *p) {
        while (*p == ' ' || *p == '\t' || *p == ',')
            p++;
        if (!*p)
            break;
        const char *start = p;
        while (*p && *p != ',' && *p != ' ' && *p != '\t' && *p != '\r' && *p != '\n')
            p++;
        size_t len = (size_t)(p - start);
        if (len > 0 && len < 128) {
            char mod[128];
            memcpy(mod, start, len);
            mod[len] = '\0';
            if (hw_load_module_single(mod, verbose) > 0)
                loaded++;
        }
    }
    return loaded;
}

/* Опциональные пользовательские правила из /lib64/modules/hwmgr.rules.
   Формат строк:
     pci <vendor_hex|*> <device_hex|*> <class_hex|*> <mod1,mod2,...>
     usb <vendor_hex|*> <product_hex|*> <mod1,mod2,...> */
static inline int hw_rules_match_pci(unsigned long vendor, unsigned long device,
                                     unsigned long cls, int verbose) {
    FILE *f = fopen(HW_RULES_FILE, "r");
    if (!f)
        return 0;
    int loaded = 0;
    char line[256];
    while (fgets(line, sizeof(line), f)) {
        char *p = line;
        while (*p == ' ' || *p == '\t')
            p++;
        if (*p == '#' || *p == '\n' || *p == '\0')
            continue;
        char bus[16], t_ven[32], t_dev[32], t_cls[32], mods[128];
        if (sscanf(p, "%15s %31s %31s %31s %127s",
                   bus, t_ven, t_dev, t_cls, mods) == 5) {
            if (strcmp(bus, "pci") == 0 &&
                hw_match_hex_token(t_ven, vendor) &&
                hw_match_hex_token(t_dev, device) &&
                hw_match_hex_token(t_cls, cls)) {
                loaded += hw_load_module_list(mods, verbose);
            }
        }
    }
    fclose(f);
    return loaded;
}

static inline int hw_rules_match_usb(unsigned long vendor, unsigned long product,
                                     int verbose) {
    FILE *f = fopen(HW_RULES_FILE, "r");
    if (!f)
        return 0;
    int loaded = 0;
    char line[256];
    while (fgets(line, sizeof(line), f)) {
        char *p = line;
        while (*p == ' ' || *p == '\t')
            p++;
        if (*p == '#' || *p == '\n' || *p == '\0')
            continue;
        char bus[16], t_ven[32], t_prod[32], mods[128];
        if (sscanf(p, "%15s %31s %31s %127s",
                   bus, t_ven, t_prod, mods) == 4) {
            if (strcmp(bus, "usb") == 0 &&
                hw_match_hex_token(t_ven, vendor) &&
                hw_match_hex_token(t_prod, product)) {
                loaded += hw_load_module_list(mods, verbose);
            }
        }
    }
    fclose(f);
    return loaded;
}

#ifdef __FreeBSD__

/* ───────────────────────────────────────────────────────────────────────────
 * FreeBSD: /dev/pci (PCIOCGETCONF), kldload(2) из /lib64/modules, /dev/devctl
 * ─────────────────────────────────────────────────────────────────────────── */

static inline int hw_load_module_single(const char *name, int verbose) {
    if (!name || !name[0])
        return 0;

    char fname[160];
    size_t nlen = strlen(name);
    int has_ko = (nlen > 3 && strcmp(name + nlen - 3, ".ko") == 0);
    int fn_n = has_ko
        ? snprintf(fname, sizeof(fname), "%s", name)
        : snprintf(fname, sizeof(fname), "%s.ko", name);
    if (fn_n < 0 || (size_t)fn_n >= sizeof(fname))
        return -1;

    /* Уже загружен в ядро? */
    if (kldfind(fname) >= 0)
        return 0;

    char path[256];
    int pn = snprintf(path, sizeof(path), "%s/%s", HW_MODULES_DIR, fname);
    if (pn < 0 || (size_t)pn >= sizeof(path))
        return -1;

    const char *target = (access(path, R_OK) == 0) ? path : name;
    int id = kldload(target);
    if (id < 0) {
        if (errno == EEXIST)
            return 0;
        if (verbose)
            fprintf(stderr, "hwmgr: kldload(%s): %s\n", target, strerror(errno));
        return -1;
    }
    if (verbose)
        printf("hwmgr: загружен модуль %s\n", target);
    return 1;
}

/* Загрузить DRM-стек из /lib64/modules в точном порядке зависимостей.
   Прошивки (i915_tgl_*.ko и т.д.) подхватывает само ядро через
   kern.module_path=/boot/kernel;/lib64/modules. */
static inline int hw_bsd_load_drm(const char *driver, int verbose) {
    char drv_path[256];
    int n = snprintf(drv_path, sizeof(drv_path), "%s/%s.ko", HW_MODULES_DIR, driver);
    if (n < 0 || (size_t)n >= sizeof(drv_path))
        return 0;
    if (access(drv_path, R_OK) != 0)
        return 0;

    static const char *const deps[] = {
        "linuxkpi_video",
        "dmabuf",
        "drm",
        "ttm"
    };
    int loaded = 0;
    for (size_t i = 0; i < sizeof(deps) / sizeof(deps[0]); i++) {
        if (hw_load_module_single(deps[i], verbose) > 0)
            loaded++;
    }
    if (hw_load_module_single(driver, verbose) > 0)
        loaded++;
    return loaded;
}

static inline int hw_bsd_match_pci(uint8_t cls, uint16_t vendor, uint16_t device,
                                   int verbose) {
    int loaded = 0;
    /* Класс 0x03 — контроллер дисплея (VGA/3D/Display). */
    if (cls == 0x03) {
        if (vendor == 0x8086) {
            loaded += hw_bsd_load_drm("i915kms", verbose);
        } else if (vendor == 0x1002) {
            int r = hw_bsd_load_drm("amdgpu", verbose);
            if (r == 0)
                r = hw_bsd_load_drm("radeonkms", verbose);
            loaded += r;
        } else if (vendor == 0x10de) {
            loaded += hw_bsd_load_drm("nvidia-drm", verbose);
        }
    }
    loaded += hw_rules_match_pci(vendor, device, cls, verbose);
    return loaded;
}

static inline int hw_coldplug(int verbose) {
    int fd = open("/dev/pci", O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        if (verbose)
            fprintf(stderr, "hwmgr: open(/dev/pci): %s\n", strerror(errno));
        return -1;
    }

    struct pci_conf confs[64];
    struct pci_conf_io pcio;
    memset(&pcio, 0, sizeof(pcio));
    pcio.match_buf_len = (u_int32_t)sizeof(confs);
    pcio.matches = confs;

    int total_loaded = 0;
    do {
        if (ioctl(fd, PCIOCGETCONF, &pcio) < 0) {
            if (verbose)
                fprintf(stderr, "hwmgr: PCIOCGETCONF: %s\n", strerror(errno));
            close(fd);
            return -1;
        }
        if (pcio.status == PCI_GETCONF_LIST_CHANGED) {
            pcio.offset = 0;
            continue;
        }
        if (pcio.status == PCI_GETCONF_ERROR)
            break;

        for (u_int32_t i = 0; i < pcio.num_matches; i++) {
            const struct pci_conf *c = &confs[i];
            total_loaded += hw_bsd_match_pci(c->pc_class, c->pc_vendor,
                                             c->pc_device, verbose);
        }
    } while (pcio.status == PCI_GETCONF_MORE_DEVS);

    close(fd);
    return total_loaded;
}

/* Вытащить шестнадцатеричное значение key=0x... из строки события devctl. */
static inline int hw_parse_hex_kv(const char *line, const char *key,
                                  unsigned long *out) {
    size_t klen = strlen(key);
    const char *p = line;
    while ((p = strstr(p, key)) != NULL) {
        if (p == line || p[-1] == ' ' || p[-1] == '\t') {
            char *end = NULL;
            unsigned long v = strtoul(p + klen, &end, 0);
            if (end != p + klen) {
                *out = v;
                return 1;
            }
        }
        p += klen;
    }
    return 0;
}

static inline void hw_bsd_handle_line(const char *line, int verbose) {
    if (!line || (line[0] != '?' && line[0] != '+'))
        return;

    unsigned long vendor = 0, device = 0, cls = 0;
    if (hw_parse_hex_kv(line, "vendor=", &vendor) &&
        hw_parse_hex_kv(line, "class=", &cls)) {
        hw_parse_hex_kv(line, "device=", &device);
        /* В devctl PCI class передаётся 24-битным (напр. 0x030000). */
        uint8_t base_cls = (cls > 0xff)
            ? (uint8_t)((cls >> 16) & 0xff)
            : (uint8_t)(cls & 0xff);
        hw_bsd_match_pci(base_cls, (uint16_t)vendor, (uint16_t)device, verbose);
        return;
    }

    unsigned long id_ven = 0, id_prod = 0;
    if (hw_parse_hex_kv(line, "idVendor=", &id_ven) &&
        hw_parse_hex_kv(line, "idProduct=", &id_prod)) {
        hw_rules_match_usb(id_ven, id_prod, verbose);
    }
}

static inline int hw_events_open(void) {
    int fd = open("/dev/devctl", O_RDONLY | O_CLOEXEC);
    if (fd >= 0)
        return fd;

    /* Если /dev/devctl занят другим демоном (EBUSY) — подключаемся к devd.pipe. */
    if (errno == EBUSY || errno == EACCES) {
        int s = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (s < 0)
            return -1;
        struct sockaddr_un sa;
        memset(&sa, 0, sizeof(sa));
        sa.sun_family = AF_UNIX;
        snprintf(sa.sun_path, sizeof(sa.sun_path), "/var/run/devd.pipe");
        if (connect(s, (struct sockaddr *)&sa, sizeof(sa)) == 0)
            return s;
        close(s);
    }
    return -1;
}

static inline int hw_events_wait_and_handle(int fd, int verbose) {
    char buf[2048];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    if (n < 0) {
        if (errno == EINTR)
            return 0;
        return -1;
    }
    if (n == 0)
        return -1;
    buf[n] = '\0';

    char *p = buf;
    while (*p) {
        char *nl = strchr(p, '\n');
        if (nl)
            *nl = '\0';
        hw_bsd_handle_line(p, verbose);
        if (!nl)
            break;
        p = nl + 1;
    }
    return 1;
}

static inline void hw_events_close(int fd) {
    if (fd >= 0)
        close(fd);
}

#else /* Linux */

/* ───────────────────────────────────────────────────────────────────────────
 * Linux: /sys/bus/{pci,usb,hid}/devices, finit_module(2) из /lib64/modules,
 *        AF_NETLINK (NETLINK_KOBJECT_UEVENT) для hotplug
 * ─────────────────────────────────────────────────────────────────────────── */

static inline int hw_linux_resolve_ko(const char *name, char *out, size_t out_sz) {
    size_t nlen = strlen(name);
    int has_ko = (nlen > 3 && strcmp(name + nlen - 3, ".ko") == 0);

    int n = has_ko
        ? snprintf(out, out_sz, "%s/%s", HW_MODULES_DIR, name)
        : snprintf(out, out_sz, "%s/%s.ko", HW_MODULES_DIR, name);
    if (n > 0 && (size_t)n < out_sz && access(out, R_OK) == 0)
        return 1;

    /* В Linux '-' и '_' в именах модулей взаимозаменяемы. */
    char alt[160];
    if (nlen < sizeof(alt)) {
        for (size_t i = 0; i <= nlen; i++)
            alt[i] = (name[i] == '-') ? '_' : name[i];
        n = has_ko
            ? snprintf(out, out_sz, "%s/%s", HW_MODULES_DIR, alt)
            : snprintf(out, out_sz, "%s/%s.ko", HW_MODULES_DIR, alt);
        if (n > 0 && (size_t)n < out_sz && access(out, R_OK) == 0)
            return 1;
    }
    return 0;
}

static inline int hw_linux_load_ko_rec(const char *name, int verbose, int depth);

/* Подгрузить зависимости из /lib64/modules/modules.dep (если файл есть). */
static inline int hw_linux_load_deps(const char *rel_ko, int verbose, int depth) {
    char dep_path[256];
    snprintf(dep_path, sizeof(dep_path), "%s/modules.dep", HW_MODULES_DIR);
    FILE *f = fopen(dep_path, "r");
    if (!f)
        return 0;

    int loaded = 0;
    size_t target_len = strlen(rel_ko);
    char line[1024];
    while (fgets(line, sizeof(line), f)) {
        char *colon = strchr(line, ':');
        if (!colon)
            continue;
        *colon = '\0';
        /* Сравнить точный относительный путь или basename. */
        const char *base = strrchr(line, '/');
        base = base ? base + 1 : line;
        if (strcmp(line, rel_ko) == 0 ||
            (strlen(base) == target_len && strcmp(base, rel_ko) == 0)) {
            char *p = colon + 1;
            while (*p) {
                while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')
                    p++;
                if (!*p)
                    break;
                char *start = p;
                while (*p && *p != ' ' && *p != '\t' && *p != '\n' && *p != '\r')
                    p++;
                char saved = *p;
                *p = '\0';
                loaded += hw_linux_load_ko_rec(start, verbose, depth + 1);
                *p = saved;
            }
            break;
        }
    }
    fclose(f);
    return loaded;
}

static inline int hw_linux_load_ko_rec(const char *name, int verbose, int depth) {
    if (!name || !name[0] || depth > 8)
        return 0;

    char path[256];
    if (!hw_linux_resolve_ko(name, path, sizeof(path)))
        return 0;

    const char *rel = path + strlen(HW_MODULES_DIR) + 1;
    int loaded = hw_linux_load_deps(rel, verbose, depth);

    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return loaded;

#ifdef SYS_finit_module
    long r = syscall(SYS_finit_module, fd, "", 0);
#else
    long r = -1;
    errno = ENOSYS;
#endif
    int err = errno;
    close(fd);

    if (r == 0) {
        if (verbose)
            printf("hwmgr: загружен модуль %s\n", path);
        return loaded + 1;
    }
    if (err == EEXIST)
        return loaded;
    if (verbose)
        fprintf(stderr, "hwmgr: finit_module(%s): %s\n", path, strerror(err));
    return loaded;
}

static inline int hw_load_module_single(const char *name, int verbose) {
    return hw_linux_load_ko_rec(name, verbose, 0);
}

/* Подобрать модуль по modalias через /lib64/modules/modules.alias (fnmatch). */
static inline int hw_linux_load_modalias(const char *modalias, int verbose) {
    if (!modalias || !modalias[0])
        return 0;

    char alias_path[256];
    snprintf(alias_path, sizeof(alias_path), "%s/modules.alias", HW_MODULES_DIR);
    FILE *f = fopen(alias_path, "r");
    if (!f)
        return 0;

    int loaded = 0;
    char line[512];
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "alias ", 6) != 0)
            continue;
        char pattern[256], modname[128];
        if (sscanf(line + 6, "%255s %127s", pattern, modname) == 2) {
            if (fnmatch(pattern, modalias, 0) == 0)
                loaded += hw_load_module_single(modname, verbose);
        }
    }
    fclose(f);
    return loaded;
}

static inline int hw_linux_read_sysfs_str(const char *path, char *buf, size_t sz) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return 0;
    ssize_t n = read(fd, buf, sz - 1);
    close(fd);
    if (n <= 0)
        return 0;
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r'))
        n--;
    buf[n] = '\0';
    return n > 0;
}

static inline int hw_linux_read_sysfs_hex(const char *path, unsigned long *out) {
    char buf[64];
    if (!hw_linux_read_sysfs_str(path, buf, sizeof(buf)))
        return 0;
    char *end = NULL;
    unsigned long v = strtoul(buf, &end, 0);
    if (end == buf)
        return 0;
    *out = v;
    return 1;
}

static inline int hw_linux_scan_bus(const char *bus, int verbose) {
    char dir_path[256];
    int dn = snprintf(dir_path, sizeof(dir_path), "/sys/bus/%s/devices", bus);
    if (dn < 0 || (size_t)dn >= sizeof(dir_path))
        return 0;

    DIR *d = opendir(dir_path);
    if (!d)
        return 0;

    int loaded = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.')
            continue;

        /* Если драйвер уже привязан (встроен в ядро или загружен) — пропускаем. */
        char p[512];
        int pn = snprintf(p, sizeof(p), "%s/%s/driver", dir_path, ent->d_name);
        struct stat st;
        if (pn > 0 && (size_t)pn < sizeof(p) && lstat(p, &st) == 0)
            continue;

        pn = snprintf(p, sizeof(p), "%s/%s/modalias", dir_path, ent->d_name);
        char modalias[256];
        if (pn > 0 && (size_t)pn < sizeof(p) &&
            hw_linux_read_sysfs_str(p, modalias, sizeof(modalias))) {
            loaded += hw_linux_load_modalias(modalias, verbose);
        }

        if (strcmp(bus, "pci") == 0) {
            unsigned long ven = 0, dev = 0, cls = 0;
            char pv[512], pd[512], pc[512];
            int n1 = snprintf(pv, sizeof(pv), "%s/%s/vendor", dir_path, ent->d_name);
            int n2 = snprintf(pd, sizeof(pd), "%s/%s/device", dir_path, ent->d_name);
            int n3 = snprintf(pc, sizeof(pc), "%s/%s/class", dir_path, ent->d_name);
            if (n1 > 0 && (size_t)n1 < sizeof(pv) &&
                n2 > 0 && (size_t)n2 < sizeof(pd) &&
                n3 > 0 && (size_t)n3 < sizeof(pc) &&
                hw_linux_read_sysfs_hex(pv, &ven) &&
                hw_linux_read_sysfs_hex(pd, &dev) &&
                hw_linux_read_sysfs_hex(pc, &cls)) {
                unsigned long base_cls = (cls > 0xff) ? ((cls >> 16) & 0xff) : cls;
                loaded += hw_rules_match_pci(ven, dev, base_cls, verbose);
            }
        } else if (strcmp(bus, "usb") == 0) {
            unsigned long ven = 0, prod = 0;
            char pv[512], pp[512];
            int n1 = snprintf(pv, sizeof(pv), "%s/%s/idVendor", dir_path, ent->d_name);
            int n2 = snprintf(pp, sizeof(pp), "%s/%s/idProduct", dir_path, ent->d_name);
            if (n1 > 0 && (size_t)n1 < sizeof(pv) &&
                n2 > 0 && (size_t)n2 < sizeof(pp) &&
                hw_linux_read_sysfs_hex(pv, &ven) &&
                hw_linux_read_sysfs_hex(pp, &prod)) {
                loaded += hw_rules_match_usb(ven, prod, verbose);
            }
        }
    }
    closedir(d);
    return loaded;
}

static inline int hw_coldplug(int verbose) {
    /* Если /lib64/modules нет (монолитное ядро без модулей) — выходим сразу. */
    if (access(HW_MODULES_DIR, R_OK) != 0)
        return 0;

    int total = 0;
    total += hw_linux_scan_bus("pci", verbose);
    total += hw_linux_scan_bus("usb", verbose);
    total += hw_linux_scan_bus("hid", verbose);
    return total;
}

static inline int hw_events_open(void) {
    int s = socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC, NETLINK_KOBJECT_UEVENT);
    if (s < 0)
        return -1;

    struct sockaddr_nl sa;
    memset(&sa, 0, sizeof(sa));
    sa.nl_family = AF_NETLINK;
    sa.nl_pid = 0;
    sa.nl_groups = 1; /* kernel uevents */

    if (bind(s, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
        close(s);
        return -1;
    }
    return s;
}

static inline int hw_events_wait_and_handle(int fd, int verbose) {
    char buf[4096];
    ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
    if (n < 0) {
        if (errno == EINTR)
            return 0;
        return -1;
    }
    if (n == 0)
        return -1;
    buf[n] = '\0';

    int is_add = 0;
    const char *modalias = NULL;
    const char *pci_id = NULL;
    const char *pci_cls = NULL;
    const char *product = NULL;

    ssize_t off = 0;
    while (off < n) {
        const char *kv = buf + off;
        size_t len = strlen(kv);
        if (strcmp(kv, "ACTION=add") == 0)
            is_add = 1;
        else if (strncmp(kv, "MODALIAS=", 9) == 0)
            modalias = kv + 9;
        else if (strncmp(kv, "PCI_ID=", 7) == 0)
            pci_id = kv + 7;
        else if (strncmp(kv, "PCI_CLASS=", 10) == 0)
            pci_cls = kv + 10;
        else if (strncmp(kv, "PRODUCT=", 8) == 0)
            product = kv + 8;
        off += (ssize_t)len + 1;
    }

    if (!is_add || access(HW_MODULES_DIR, R_OK) != 0)
        return 1;

    if (modalias)
        hw_linux_load_modalias(modalias, verbose);

    if (pci_id && pci_cls) {
        unsigned long ven = 0, dev = 0, cls = 0;
        if (sscanf(pci_id, "%lx:%lx", &ven, &dev) == 2) {
            cls = strtoul(pci_cls, NULL, 16);
            unsigned long base_cls = (cls > 0xff) ? ((cls >> 16) & 0xff) : cls;
            hw_rules_match_pci(ven, dev, base_cls, verbose);
        }
    } else if (product) {
        unsigned long ven = 0, prod = 0;
        if (sscanf(product, "%lx/%lx", &ven, &prod) == 2)
            hw_rules_match_usb(ven, prod, verbose);
    }
    return 1;
}

static inline void hw_events_close(int fd) {
    if (fd >= 0)
        close(fd);
}

#endif

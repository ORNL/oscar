#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define TAR_BLOCK_SIZE 512U
#define IO_BUF_SIZE (256U * 1024U)
#define SLAB_SIZE (8U * 1024U * 1024U)
#define MAX_GNU_LONGNAME (64U * 1024U)
#define MAX_PAX_HEADER (1024U * 1024U)
#define MAX_MEMBER_PATH (64U * 1024U)

/* ---------------- Buffered STDIN Reader ---------------- */

typedef struct {
    unsigned char buf[IO_BUF_SIZE];
    size_t pos;
    size_t len;
    bool eof;
} StreamReader;

static int sr_fill(StreamReader *sr) {
    sr->pos = 0;
    sr->len = 0;
    while (true) {
        ssize_t n = read(STDIN_FILENO, sr->buf, sizeof(sr->buf));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) {
            sr->eof = true;
            return 0;
        }
        sr->len = (size_t)n;
        return 1;
    }
}

/* Returns: 1 on full read, 0 on clean EOF at byte 0, -1 on short read or I/O error. */
static int sr_read_block(StreamReader *sr, unsigned char out[TAR_BLOCK_SIZE]) {
    size_t got = 0;
    while (got < TAR_BLOCK_SIZE) {
        if (sr->pos == sr->len) {
            int r = sr_fill(sr);
            if (r < 0) return -1;
            if (r == 0) return (got == 0) ? 0 : -1;
        }
        size_t avail = sr->len - sr->pos;
        size_t take = TAR_BLOCK_SIZE - got;
        if (take > avail) take = avail;
        memcpy(out + got, sr->buf + sr->pos, take);
        sr->pos += take;
        got += take;
    }
    return 1;
}

static bool sr_read_exact(StreamReader *sr, unsigned char *out, size_t n) {
    size_t got = 0;
    while (got < n) {
        if (sr->pos == sr->len) {
            int r = sr_fill(sr);
            if (r <= 0) return false;
        }
        size_t avail = sr->len - sr->pos;
        size_t take = n - got;
        if (take > avail) take = avail;
        memcpy(out + got, sr->buf + sr->pos, take);
        sr->pos += take;
        got += take;
    }
    return true;
}

static bool sr_skip_exact(StreamReader *sr, uint64_t n) {
    while (n > 0) {
        if (sr->pos == sr->len) {
            int r = sr_fill(sr);
            if (r <= 0) return false;
        }
        size_t avail = sr->len - sr->pos;
        uint64_t take = (n < (uint64_t)avail) ? n : (uint64_t)avail;
        sr->pos += (size_t)take;
        n -= take;
    }
    return true;
}

static bool write_all_fd(int fd, const unsigned char *buf, size_t n) {
    size_t written = 0;
    while (written < n) {
        ssize_t w = write(fd, buf + written, n - written);
        if (w < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        written += (size_t)w;
    }
    return true;
}

static bool sr_copy_to_fd(StreamReader *sr, int fd, uint64_t n) {
    while (n > 0) {
        if (sr->pos == sr->len) {
            int r = sr_fill(sr);
            if (r <= 0) return false;
        }
        size_t avail = sr->len - sr->pos;
        size_t take = (n < (uint64_t)avail) ? (size_t)n : avail;
        if (!write_all_fd(fd, sr->buf + sr->pos, take)) return false;
        sr->pos += take;
        n -= (uint64_t)take;
    }
    return true;
}

/* ---------------- String Slab Arena & Open-Addressed Hash Set ---------------- */

typedef struct {
    char **slabs;
    size_t slab_count;
    size_t slab_cap;
    size_t cur_used;
} StringArena;

static void arena_init(StringArena *a) {
    memset(a, 0, sizeof(*a));
}

static void arena_free(StringArena *a) {
    for (size_t i = 0; i < a->slab_count; i++) free(a->slabs[i]);
    free(a->slabs);
    memset(a, 0, sizeof(*a));
}

static bool arena_alloc(StringArena *a, const char *str, size_t len, uint32_t *out_slab, uint32_t *out_off) {
    size_t need = len + 1;
    if (need > SLAB_SIZE) return false;
    if (a->slab_count == 0 || a->cur_used + need > SLAB_SIZE) {
        if (a->slab_count == a->slab_cap) {
            size_t next_cap = a->slab_cap ? a->slab_cap * 2 : 16;
            char **next = (char **)realloc(a->slabs, next_cap * sizeof(char *));
            if (!next) return false;
            a->slabs = next;
            a->slab_cap = next_cap;
        }
        char *slab = (char *)malloc(SLAB_SIZE);
        if (!slab) return false;
        a->slabs[a->slab_count++] = slab;
        a->cur_used = 0;
    }
    uint32_t idx = (uint32_t)(a->slab_count - 1);
    uint32_t off = (uint32_t)a->cur_used;
    memcpy(a->slabs[idx] + off, str, len);
    a->slabs[idx][off + len] = '\0';
    a->cur_used += need;
    *out_slab = idx;
    *out_off = off;
    return true;
}

static inline const char *arena_get(const StringArena *a, uint32_t slab, uint32_t off) {
    return a->slabs[slab] + off;
}

static inline uint64_t fnv1a_64(const char *s, size_t len) {
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < len; i++) {
        h ^= (unsigned char)s[i];
        h *= 1099511628211ULL;
    }
    return h ? h : 1ULL;
}

typedef struct {
    uint64_t hash;
    uint32_t slab;
    uint32_t off;
    uint32_t len;
    unsigned char type; /* '-' or 'd', 0 = empty */
} PathSlot;

typedef struct {
    PathSlot *slots;
    size_t cap;
    size_t count;
    StringArena arena;
} PathTable;

static bool pt_init(PathTable *pt, size_t initial_cap) {
    memset(pt, 0, sizeof(*pt));
    arena_init(&pt->arena);
    pt->slots = (PathSlot *)calloc(initial_cap, sizeof(PathSlot));
    if (!pt->slots) return false;
    pt->cap = initial_cap;
    return true;
}

static void pt_free(PathTable *pt) {
    free(pt->slots);
    arena_free(&pt->arena);
    memset(pt, 0, sizeof(*pt));
}

static bool pt_grow(PathTable *pt) {
    size_t next_cap = pt->cap * 2;
    PathSlot *next = (PathSlot *)calloc(next_cap, sizeof(PathSlot));
    if (!next) return false;
    size_t mask = next_cap - 1;
    for (size_t i = 0; i < pt->cap; i++) {
        if (pt->slots[i].type == 0) continue;
        size_t idx = (size_t)(pt->slots[i].hash & mask);
        while (next[idx].type != 0) idx = (idx + 1) & mask;
        next[idx] = pt->slots[i];
    }
    free(pt->slots);
    pt->slots = next;
    pt->cap = next_cap;
    return true;
}

/* Returns: 1 inserted, 0 duplicate, -1 OOM */
static int pt_insert(PathTable *pt, const char *path, size_t len, unsigned char type) {
    if ((pt->count + 1) * 10 >= pt->cap * 6) {
        if (!pt_grow(pt)) return -1;
    }
    uint64_t h = fnv1a_64(path, len);
    size_t mask = pt->cap - 1;
    size_t idx = (size_t)(h & mask);
    while (pt->slots[idx].type != 0) {
        PathSlot *s = &pt->slots[idx];
        if (s->hash == h && s->len == (uint32_t)len &&
            memcmp(arena_get(&pt->arena, s->slab, s->off), path, len) == 0) {
            return 0;
        }
        idx = (idx + 1) & mask;
    }
    uint32_t slab = 0, off = 0;
    if (!arena_alloc(&pt->arena, path, len, &slab, &off)) return -1;
    pt->slots[idx].hash = h;
    pt->slots[idx].slab = slab;
    pt->slots[idx].off = off;
    pt->slots[idx].len = (uint32_t)len;
    pt->slots[idx].type = type;
    pt->count++;
    return 1;
}

/* Returns member type ('-' or 'd'), or 0 if absent. */
static unsigned char pt_find(const PathTable *pt, const char *path, size_t len) {
    if (pt->cap == 0) return 0;
    uint64_t h = fnv1a_64(path, len);
    size_t mask = pt->cap - 1;
    size_t idx = (size_t)(h & mask);
    while (pt->slots[idx].type != 0) {
        const PathSlot *s = &pt->slots[idx];
        if (s->hash == h && s->len == (uint32_t)len &&
            memcmp(arena_get(&pt->arena, s->slab, s->off), path, len) == 0) {
            return s->type;
        }
        idx = (idx + 1) & mask;
    }
    return 0;
}

/* ---------------- Allowlist Matcher & Confined Extractor ---------------- */

typedef struct {
    PathTable exact;
    char **prefixes;
    size_t *prefix_lens;
    size_t prefix_count;
    size_t prefix_cap;
    int extract_dir_fd;
    bool enabled;
} AllowlistExtractor;

static void al_init(AllowlistExtractor *al) {
    memset(al, 0, sizeof(*al));
    al->extract_dir_fd = -1;
}

static void al_free(AllowlistExtractor *al) {
    if (al->enabled) pt_free(&al->exact);
    for (size_t i = 0; i < al->prefix_count; i++) free(al->prefixes[i]);
    free(al->prefixes);
    free(al->prefix_lens);
    if (al->extract_dir_fd >= 0) close(al->extract_dir_fd);
    memset(al, 0, sizeof(*al));
    al->extract_dir_fd = -1;
}

static bool valid_canonical_allowlist_path(const char *p, size_t len) {
    if (len == 0 || len >= MAX_MEMBER_PATH) return false;
    if (p[0] == '/' || strcmp(p, ".") == 0 || strcmp(p, "..") == 0) return false;
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)p[i];
        if (c < 0x20 || c == 0x7f || c == '\\') return false;
    }
    if (strncmp(p, "../", 3) == 0 || strstr(p, "/../") != NULL) return false;
    if (len >= 3 && strcmp(p + len - 3, "/..") == 0) return false;
    if (strstr(p, "//") != NULL || strncmp(p, "./", 2) == 0 || strstr(p, "/./") != NULL) return false;
    if (len >= 2 && strcmp(p + len - 2, "/.") == 0) return false;
    if (p[len - 1] == '/') return false;
    return true;
}

static bool al_load(AllowlistExtractor *al, const char *allowlist_path, const char *extract_dir) {
    if (!pt_init(&al->exact, 256)) return false;
    al->enabled = true;
    al->extract_dir_fd = open(extract_dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (al->extract_dir_fd < 0) {
        fprintf(stderr, "cannot open extract directory %s: %s\n", extract_dir, strerror(errno));
        return false;
    }

    FILE *f = fopen(allowlist_path, "rb");
    if (!f) {
        fprintf(stderr, "cannot open extract allowlist %s: %s\n", allowlist_path, strerror(errno));
        return false;
    }
    char *line = NULL;
    size_t cap = 0;
    ssize_t nread;
    while ((nread = getline(&line, &cap, f)) != -1) {
        size_t len = (size_t)nread;
        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) line[--len] = '\0';
        if (len == 0) continue;
        if (len >= 2 && line[len - 2] == '/' && line[len - 1] == '*') {
            size_t plen = len - 2;
            line[plen] = '\0';
            if (!valid_canonical_allowlist_path(line, plen)) {
                fprintf(stderr, "unsafe allowlist prefix: %s\n", line);
                free(line);
                fclose(f);
                return false;
            }
            if (al->prefix_count == al->prefix_cap) {
                size_t next = al->prefix_cap ? al->prefix_cap * 2 : 16;
                char **np = (char **)realloc(al->prefixes, next * sizeof(char *));
                if (!np) {
                    free(line);
                    fclose(f);
                    return false;
                }
                al->prefixes = np;
                size_t *nl = (size_t *)realloc(al->prefix_lens, next * sizeof(size_t));
                if (!nl) {
                    free(line);
                    fclose(f);
                    return false;
                }
                al->prefix_lens = nl;
                al->prefix_cap = next;
            }
            char *copy = (char *)malloc(plen + 1);
            if (!copy) {
                free(line);
                fclose(f);
                return false;
            }
            memcpy(copy, line, plen + 1);
            al->prefixes[al->prefix_count] = copy;
            al->prefix_lens[al->prefix_count] = plen;
            al->prefix_count++;
        } else {
            if (!valid_canonical_allowlist_path(line, len)) {
                fprintf(stderr, "unsafe allowlist entry: %s\n", line);
                free(line);
                fclose(f);
                return false;
            }
            if (pt_insert(&al->exact, line, len, '-') < 0) {
                free(line);
                fclose(f);
                return false;
            }
        }
    }
    free(line);
    if (ferror(f)) {
        fclose(f);
        return false;
    }
    fclose(f);
    return true;
}

static bool al_matches(const AllowlistExtractor *al, const char *canonical, size_t len) {
    if (!al->enabled) return false;
    if (strcmp(canonical, ".") == 0) return false;
    if (pt_find(&al->exact, canonical, len) != 0) return true;
    for (size_t i = 0; i < al->prefix_count; i++) {
        size_t plen = al->prefix_lens[i];
        if (len == plen && memcmp(canonical, al->prefixes[i], plen) == 0) return true;
        if (len > plen && canonical[plen] == '/' && memcmp(canonical, al->prefixes[i], plen) == 0) {
            return true;
        }
    }
    return false;
}

/* Open/create every intermediate directory under base_fd with O_NOFOLLOW + 0700. */
static int open_or_mkdir_parents(int base_fd, const char *canonical, const char **out_leaf) {
    int cur_fd = dup(base_fd);
    if (cur_fd < 0) return -1;
    const char *p = canonical;
    while (true) {
        const char *slash = strchr(p, '/');
        if (!slash) {
            *out_leaf = p;
            return cur_fd;
        }
        size_t comp_len = (size_t)(slash - p);
        if (comp_len == 0 || comp_len > NAME_MAX) {
            close(cur_fd);
            return -1;
        }
        char comp[NAME_MAX + 1];
        memcpy(comp, p, comp_len);
        comp[comp_len] = '\0';
        if (mkdirat(cur_fd, comp, 0700) != 0 && errno != EEXIST) {
            close(cur_fd);
            return -1;
        }
        int next_fd = openat(cur_fd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        close(cur_fd);
        if (next_fd < 0) return -1;
        cur_fd = next_fd;
        p = slash + 1;
    }
}

static bool al_extract_member(const AllowlistExtractor *al, const char *canonical, unsigned char type,
                              uint64_t size, StreamReader *sr) {
    const char *leaf = NULL;
    int parent_fd = open_or_mkdir_parents(al->extract_dir_fd, canonical, &leaf);
    if (parent_fd < 0 || !leaf || !*leaf) {
        if (parent_fd >= 0) close(parent_fd);
        return false;
    }
    if (type == 'd') {
        bool ok = true;
        if (mkdirat(parent_fd, leaf, 0700) != 0) {
            if (errno != EEXIST) {
                ok = false;
            } else {
                struct stat st;
                if (fstatat(parent_fd, leaf, &st, AT_SYMLINK_NOFOLLOW) != 0 || !S_ISDIR(st.st_mode)) {
                    ok = false;
                }
            }
        }
        close(parent_fd);
        return ok;
    }
    int fd = openat(parent_fd, leaf, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    close(parent_fd);
    if (fd < 0) return false;
    bool ok = sr_copy_to_fd(sr, fd, size);
    if (close(fd) != 0) ok = false;
    return ok;
}

/* ---------------- Tar Header & PAX Parsing Helpers ---------------- */

static bool is_zero_block(const unsigned char block[TAR_BLOCK_SIZE]) {
    for (size_t i = 0; i < TAR_BLOCK_SIZE; i++) {
        if (block[i] != 0) return false;
    }
    return true;
}

static bool parse_octal(const unsigned char *field, size_t len, uint64_t *out) {
    size_t i = 0;
    while (i < len && (field[i] == ' ' || field[i] == '\0')) i++;
    if (i == len) {
        *out = 0;
        return true;
    }
    uint64_t val = 0;
    bool saw_digit = false;
    for (; i < len; i++) {
        unsigned char c = field[i];
        if (c == '\0' || c == ' ') break;
        if (c < '0' || c > '7') return false;
        saw_digit = true;
        if (val > (UINT64_MAX >> 3)) return false;
        val = (val << 3) | (uint64_t)(c - '0');
    }
    for (; i < len; i++) {
        if (field[i] != '\0' && field[i] != ' ') return false;
    }
    if (!saw_digit) return false;
    *out = val;
    return true;
}

static bool parse_tar_size(const unsigned char field[12], uint64_t *out) {
    if ((field[0] & 0x80U) != 0) {
        /* GNU base-256 non-negative size encoding. */
        if (field[0] == 0xffU) return false;
        uint64_t val = (uint64_t)(field[0] & 0x7fU);
        for (size_t i = 1; i < 12; i++) {
            if (val > (UINT64_MAX >> 8)) return false;
            val = (val << 8) | (uint64_t)field[i];
        }
        *out = val;
        return true;
    }
    return parse_octal(field, 12, out);
}

static bool verify_tar_checksum(const unsigned char hdr[TAR_BLOCK_SIZE]) {
    uint64_t expected = 0;
    if (!parse_octal(hdr + 148, 8, &expected)) return false;
    uint64_t sum = 0;
    for (size_t i = 0; i < TAR_BLOCK_SIZE; i++) {
        sum += (i >= 148 && i < 156) ? (uint64_t)' ' : (uint64_t)hdr[i];
    }
    return sum == expected;
}

static bool is_allowed_pax_key(const unsigned char *key, size_t key_len) {
    static const char *const allowed[] = {
        "path", "size", "mtime", "atime", "ctime", "uid", "gid", "uname", "gname"
    };
    for (size_t i = 0; i < sizeof(allowed) / sizeof(allowed[0]); i++) {
        size_t alen = strlen(allowed[i]);
        if (key_len == alen && memcmp(key, allowed[i], alen) == 0) {
            return true;
        }
    }
    return false;
}

static bool parse_pax_payload(const unsigned char *data, size_t len, bool is_global,
                              char **pax_path, bool *has_pax_size, uint64_t *pax_size) {
    size_t pos = 0;
    while (pos < len) {
        size_t start = pos;
        if (data[pos] < '1' || data[pos] > '9') return false;
        uint64_t rec_len = 0;
        while (pos < len && data[pos] >= '0' && data[pos] <= '9') {
            rec_len = rec_len * 10 + (uint64_t)(data[pos] - '0');
            if (rec_len > MAX_PAX_HEADER) return false;
            pos++;
        }
        if (pos >= len || data[pos] != ' ') return false;
        pos++;
        if (rec_len < (uint64_t)(pos - start + 2) || start + rec_len > len) return false;
        size_t rec_end = start + (size_t)rec_len;
        if (data[rec_end - 1] != '\n') return false;
        const unsigned char *eq = (const unsigned char *)memchr(data + pos, '=', rec_end - 1 - pos);
        if (!eq) return false;
        size_t key_len = (size_t)(eq - (data + pos));
        const unsigned char *val = eq + 1;
        size_t val_len = (size_t)((data + rec_end - 1) - val);

        if (!is_allowed_pax_key(data + pos, key_len)) {
            return false;
        }

        if (key_len == 4 && memcmp(data + pos, "path", 4) == 0) {
            if (is_global) return false;
            if (val_len == 0 || val_len >= MAX_MEMBER_PATH) return false;
            if (memchr(val, '\0', val_len) != NULL) return false;
            free(*pax_path);
            *pax_path = (char *)malloc(val_len + 1);
            if (!*pax_path) return false;
            memcpy(*pax_path, val, val_len);
            (*pax_path)[val_len] = '\0';
        } else if (key_len == 4 && memcmp(data + pos, "size", 4) == 0) {
            if (is_global) return false;
            if (val_len == 0 || val_len > 20) return false;
            uint64_t parsed = 0;
            for (size_t k = 0; k < val_len; k++) {
                if (val[k] < '0' || val[k] > '9') return false;
                uint64_t digit = (uint64_t)(val[k] - '0');
                if (parsed > (UINT64_MAX - digit) / 10) return false;
                parsed = parsed * 10 + digit;
            }
            *pax_size = parsed;
            *has_pax_size = true;
        }
        pos = rec_end;
    }
    return true;
}

/* ---------------- Label Layout Validators ---------------- */

static bool is_digit_str(const char *s, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (s[i] < '0' || s[i] > '9') return false;
    }
    return true;
}

static bool is_lower_hex_str(const char *s, size_t n) {
    for (size_t i = 0; i < n; i++) {
        char c = s[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    }
    return true;
}

static bool is_upper_hex_str(const char *s, size_t n) {
    for (size_t i = 0; i < n; i++) {
        char c = s[i];
        if (!((c >= '0' && c <= '9') || (c >= 'A' && c <= 'F'))) return false;
    }
    return true;
}

static bool is_profile_component(const char *s, size_t len) {
    if (len == 0) return false;
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        if (!(isalnum(c) || c == '_' || c == '-')) return false;
    }
    return true;
}

static bool is_date_yyyy_mm_dd(const char *s) {
    return is_digit_str(s, 4) && s[4] == '-' && is_digit_str(s + 5, 2) &&
           s[7] == '-' && is_digit_str(s + 8, 2);
}

static bool is_lower_uuid(const char *s) {
    return is_lower_hex_str(s, 8) && s[8] == '-' &&
           is_lower_hex_str(s + 9, 4) && s[13] == '-' &&
           is_lower_hex_str(s + 14, 4) && s[18] == '-' &&
           is_lower_hex_str(s + 19, 4) && s[23] == '-' &&
           is_lower_hex_str(s + 24, 12);
}

static bool validate_cold_archive_member(const char *canonical, size_t len, unsigned char type) {
    static const char prefix[] = "datasets/observations/date=";
    const size_t prefix_len = sizeof(prefix) - 1;
    if (type == 'd') {
        if (strcmp(canonical, ".") == 0 ||
            strcmp(canonical, "datasets") == 0 ||
            strcmp(canonical, "datasets/observations") == 0) {
            return true;
        }
        if (len == prefix_len + 10 &&
            memcmp(canonical, prefix, prefix_len) == 0 &&
            is_date_yyyy_mm_dd(canonical + prefix_len)) {
            return true;
        }
        if (len > prefix_len + 10 + 9 &&
            memcmp(canonical, prefix, prefix_len) == 0 &&
            is_date_yyyy_mm_dd(canonical + prefix_len) &&
            memcmp(canonical + prefix_len + 10, "/profile=", 9) == 0) {
            const char *prof = canonical + prefix_len + 10 + 9;
            size_t prof_len = len - (prefix_len + 10 + 9);
            if (!is_profile_component(prof, prof_len)) {
                fprintf(stderr, "cold-archive directory has an invalid profile component: %s\n", canonical);
                return false;
            }
            return true;
        }
        fprintf(stderr, "cold-archive contains a directory outside the approved datasets layout: %s\n", canonical);
        return false;
    }

    /* Regular file under datasets/observations/date=YYYY-MM-DD/profile=<prof>/generation-<uuid>.(parquet|schemas.json.gz|manifest.json) */
    if (len <= prefix_len + 10 + 9 ||
        memcmp(canonical, prefix, prefix_len) != 0 ||
        !is_date_yyyy_mm_dd(canonical + prefix_len) ||
        memcmp(canonical + prefix_len + 10, "/profile=", 9) != 0) {
        fprintf(stderr, "cold-archive contains a file outside the approved generation-object layout: %s\n", canonical);
        return false;
    }
    const char *prof = canonical + prefix_len + 10 + 9;
    const char *slash = strchr(prof, '/');
    if (!slash || !is_profile_component(prof, (size_t)(slash - prof))) {
        fprintf(stderr, "cold-archive contains a file outside the approved generation-object layout: %s\n", canonical);
        return false;
    }
    const char *fname = slash + 1;
    size_t flen = (size_t)((canonical + len) - fname);
    if (flen <= 11 + 36 || memcmp(fname, "generation-", 11) != 0 || !is_lower_uuid(fname + 11)) {
        fprintf(stderr, "cold-archive contains a file outside the approved generation-object layout: %s\n", canonical);
        return false;
    }
    const char *ext = fname + 11 + 36;
    if (strcmp(ext, ".parquet") != 0 &&
        strcmp(ext, ".schemas.json.gz") != 0 &&
        strcmp(ext, ".manifest.json") != 0) {
        fprintf(stderr, "cold-archive contains a file outside the approved generation-object layout: %s\n", canonical);
        return false;
    }
    return true;
}

static bool validate_wal_archive_member(const char *canonical, size_t len, unsigned char type) {
    if (type == 'd') {
        if (strcmp(canonical, ".") == 0) return true;
        fprintf(stderr, "wal-archive contains an unexpected directory: %s\n", canonical);
        return false;
    }
    if (len == 24 && is_upper_hex_str(canonical, 24)) return true;
    if (len == 8 + 8 && is_upper_hex_str(canonical, 8) && strcmp(canonical + 8, ".history") == 0) return true;
    if (len == 24 + 1 + 8 + 7 && is_upper_hex_str(canonical, 24) && canonical[24] == '.' &&
        is_upper_hex_str(canonical + 25, 8) && strcmp(canonical + 33, ".backup") == 0) {
        return true;
    }
    fprintf(stderr, "wal-archive contains an invalid PostgreSQL archive filename: %s\n", canonical);
    return false;
}

static bool contains_storage_root_component(const char *raw, size_t len) {
    static const char marker[] = ".oscar-storage-root";
    const size_t mlen = sizeof(marker) - 1;
    const char *p = raw;
    while (p < raw + len) {
        const char *slash = strchr(p, '/');
        size_t clen = slash ? (size_t)(slash - p) : (size_t)((raw + len) - p);
        if (clen == mlen && memcmp(p, marker, mlen) == 0) return true;
        if (!slash) break;
        p = slash + 1;
    }
    return false;
}

static bool validate_deployment_secrets_exact(const PathTable *pt) {
    static const struct { const char *path; unsigned char type; } base[] = {
        {".env", '-'},
        {"secrets", 'd'},
        {"secrets/backup-key.txt", '-'},
        {"secrets/oscar-admin-password.txt", '-'},
        {"secrets/oscar-db-password.txt", '-'},
        {"secrets/postgres-bootstrap-password.txt", '-'},
        {"tls", 'd'},
        {"tls/server.crt", '-'},
        {"tls/server.key", '-'},
    };
    size_t expected_count = sizeof(base) / sizeof(base[0]);
    for (size_t i = 0; i < sizeof(base) / sizeof(base[0]); i++) {
        unsigned char t = pt_find(pt, base[i].path, strlen(base[i].path));
        if (t != base[i].type) {
            fputs("deployment-secrets archive does not contain exactly the approved credential files\n", stderr);
            return false;
        }
    }
    if (pt_find(pt, "tls/local-ca.crt", strlen("tls/local-ca.crt")) == '-') {
        expected_count++;
    }
    if (pt_find(pt, "tls/local-ca.key", strlen("tls/local-ca.key")) == '-') {
        expected_count++;
    }
    unsigned char ra_dir = pt_find(pt, "remote-access", strlen("remote-access"));
    if (ra_dir == 'd') {
        if (pt_find(pt, "remote-access/tunnel.env", strlen("remote-access/tunnel.env")) != '-') {
            fputs("deployment-secrets remote-access directory must contain regular file tunnel.env\n", stderr);
            return false;
        }
        expected_count += 2;
        if (pt_find(pt, "remote-access/tunnel-auth-key.txt", strlen("remote-access/tunnel-auth-key.txt")) == '-') {
            expected_count++;
        }
        if (pt_find(pt, "remote-access/tailscaled.state", strlen("remote-access/tailscaled.state")) == '-') {
            expected_count++;
        }
    }
    if (pt->count != expected_count) {
        fputs("deployment-secrets archive does not contain exactly the approved credential files\n", stderr);
        return false;
    }
    return true;
}

static bool validate_release_config_exact(const PathTable *pt) {
    static const char *const expected[] = {
        ".dockerignore",
        ".env.example",
        "DEPLOYMENT.md",
        "QUICKSTART.md",
        "compose.yaml",
        "docker/gateway/default.conf",
        "docker/oscar/archive-object-helper.sh",
        "docker/oscar/atomic-publish.c",
        "docker/oscar/tar-validate.c",
        "docker/oscar/Dockerfile",
        "docker/oscar/entrypoint.sh",
        "oscar-setup.ps1",
        "oscar-setup.sh",
        "oscar-storage.ps1",
        "oscar-storage.sh",
        "oscar.bat",
        "oscar.sh",
        "postgis/Dockerfile",
        "postgis/archive-wal.sh",
        "postgis/merge-wal-restore.sh",
        "postgis/prepare-restore.sh",
        "postgis/upgrade-pg-cluster.sh",
        "postgis/init-app-role.sh",
        "postgis/init-extensions.sql",
        "validate-storage-archive.sh",
    };
    const size_t n = sizeof(expected) / sizeof(expected[0]);
    if (pt->count != n) {
        fputs("release-config archive does not contain exactly the approved release files\n", stderr);
        return false;
    }
    for (size_t i = 0; i < n; i++) {
        if (pt_find(pt, expected[i], strlen(expected[i])) != '-') {
            fputs("release-config archive does not contain exactly the approved release files\n", stderr);
            return false;
        }
    }
    return true;
}

static bool check_prefix_collisions(const PathTable *pt, const char *label) {
    bool ok = true;
    for (size_t i = 0; i < pt->cap; i++) {
        if (pt->slots[i].type == 0) continue;
        const char *path = arena_get(&pt->arena, pt->slots[i].slab, pt->slots[i].off);
        size_t len = pt->slots[i].len;
        for (size_t pos = len; pos > 0; pos--) {
            if (path[pos - 1] == '/') {
                size_t plen = pos - 1;
                unsigned char pt_type = pt_find(pt, path, plen);
                if (pt_type != 0 && pt_type != 'd') {
                    fprintf(stderr, "%s archive contains a file/directory prefix collision: %.*s\n",
                            label, (int)plen, path);
                    ok = false;
                }
            }
        }
    }
    return ok;
}

/* ---------------- Main ---------------- */

static void usage(void) {
    fputs("usage: oscar-tar-validate LABEL [--extract-allowlist FILE --extract-dir DIR]\n", stderr);
}

int main(int argc, char **argv) {
    if (argc < 2) {
        usage();
        return 2;
    }
    const char *label = argv[1];
    const char *allowlist_path = NULL;
    const char *extract_dir = NULL;
    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--extract-allowlist") == 0 && i + 1 < argc) {
            allowlist_path = argv[++i];
        } else if (strcmp(argv[i], "--extract-dir") == 0 && i + 1 < argc) {
            extract_dir = argv[++i];
        } else {
            usage();
            return 2;
        }
    }
    if ((allowlist_path != NULL) != (extract_dir != NULL)) {
        usage();
        return 2;
    }

    AllowlistExtractor extractor;
    al_init(&extractor);
    if (allowlist_path && !al_load(&extractor, allowlist_path, extract_dir)) {
        al_free(&extractor);
        return 1;
    }

    PathTable pt;
    if (!pt_init(&pt, 1024)) {
        fputs("out of memory initializing tar validator\n", stderr);
        al_free(&extractor);
        return 1;
    }

    StreamReader sr;
    memset(&sr, 0, sizeof(sr));
    unsigned char hdr[TAR_BLOCK_SIZE];
    char *gnu_longname = NULL;
    char *pax_path = NULL;
    bool saw_pax_x = false;
    bool has_pax_size = false;
    uint64_t pax_size = 0;
    size_t zero_blocks = 0;
    int rc = 1;

    while (true) {
        int br = sr_read_block(&sr, hdr);
        if (br < 0) {
            fprintf(stderr, "%s archive is truncated or unreadable\n", label);
            goto done;
        }
        if (br == 0) {
            if (zero_blocks == 0) {
                fprintf(stderr, "%s archive is truncated (missing end-of-archive blocks)\n", label);
                goto done;
            }
            break;
        }
        if (is_zero_block(hdr)) {
            zero_blocks++;
            continue;
        }
        if (zero_blocks > 0) {
            fprintf(stderr, "%s archive contains trailing data after end-of-archive marker\n", label);
            goto done;
        }
        if (!verify_tar_checksum(hdr)) {
            fprintf(stderr, "%s archive contains a corrupt tar header checksum\n", label);
            goto done;
        }

        uint64_t hdr_size = 0;
        if (!parse_tar_size(hdr + 124, &hdr_size)) {
            fprintf(stderr, "%s archive contains an invalid member size\n", label);
            goto done;
        }
        unsigned char typeflag = hdr[156];

        if (typeflag == 'L') {
            if (gnu_longname != NULL || saw_pax_x || pax_path != NULL || has_pax_size
                || hdr_size == 0 || hdr_size > MAX_GNU_LONGNAME) {
                fprintf(stderr, "%s archive contains an invalid GNU longname header\n", label);
                goto done;
            }
            gnu_longname = (char *)malloc((size_t)hdr_size + 1);
            if (!gnu_longname) goto done;
            if (!sr_read_exact(&sr, (unsigned char *)gnu_longname, (size_t)hdr_size)) {
                fprintf(stderr, "%s archive is truncated inside GNU longname header\n", label);
                goto done;
            }
            size_t nlen = (size_t)hdr_size;
            if (nlen > 0 && gnu_longname[nlen - 1] == '\0') nlen--;
            if (memchr(gnu_longname, '\0', nlen) != NULL) {
                fprintf(stderr, "%s archive contains a control character in a member name\n", label);
                goto done;
            }
            gnu_longname[nlen] = '\0';
            uint64_t pad = (TAR_BLOCK_SIZE - (hdr_size % TAR_BLOCK_SIZE)) % TAR_BLOCK_SIZE;
            if (!sr_skip_exact(&sr, pad)) {
                fprintf(stderr, "%s archive is truncated after GNU longname header\n", label);
                goto done;
            }
            continue;
        }

        if (typeflag == 'x' || typeflag == 'g') {
            if (typeflag == 'x' && (saw_pax_x || gnu_longname != NULL)) {
                fprintf(stderr, "%s archive contains stacked or mixed extended headers\n", label);
                goto done;
            }
            if (hdr_size > MAX_PAX_HEADER) {
                fprintf(stderr, "%s archive contains an oversized PAX header\n", label);
                goto done;
            }
            unsigned char *pax_buf = hdr_size ? (unsigned char *)malloc((size_t)hdr_size) : NULL;
            if (hdr_size && !pax_buf) goto done;
            if (hdr_size && !sr_read_exact(&sr, pax_buf, (size_t)hdr_size)) {
                free(pax_buf);
                fprintf(stderr, "%s archive is truncated inside PAX header\n", label);
                goto done;
            }
            bool ok = parse_pax_payload(pax_buf, (size_t)hdr_size, typeflag == 'g',
                                        &pax_path, &has_pax_size, &pax_size);
            free(pax_buf);
            if (!ok) {
                fprintf(stderr, "%s archive contains a malformed PAX header\n", label);
                goto done;
            }
            if (typeflag == 'x') {
                saw_pax_x = true;
            }
            uint64_t pad = (TAR_BLOCK_SIZE - (hdr_size % TAR_BLOCK_SIZE)) % TAR_BLOCK_SIZE;
            if (!sr_skip_exact(&sr, pad)) {
                fprintf(stderr, "%s archive is truncated after PAX header\n", label);
                goto done;
            }
            continue;
        }

        unsigned char member_type = 0;
        if (typeflag == '0' || typeflag == '\0') {
            member_type = '-';
        } else if (typeflag == '5') {
            member_type = 'd';
        } else {
            fprintf(stderr, "%s archive contains a forbidden member type (%c)\n",
                    label, isprint(typeflag) ? (char)typeflag : '?');
            goto done;
        }

        uint64_t size = has_pax_size ? pax_size : hdr_size;
        if (member_type == 'd' && size != 0) {
            fprintf(stderr, "%s archive contains a directory member with non-zero payload\n", label);
            goto done;
        }

        /* Reconstruct raw member name. */
        char stack_name[300];
        const char *member = NULL;
        size_t member_len = 0;
        if (pax_path != NULL) {
            member = pax_path;
            member_len = strlen(pax_path);
        } else if (gnu_longname != NULL) {
            member = gnu_longname;
            member_len = strlen(gnu_longname);
        } else {
            size_t name_len = strnlen((const char *)hdr, 100);
            size_t prefix_len = 0;
            if (memcmp(hdr + 257, "ustar\0", 6) == 0 && hdr[345] != '\0') {
                prefix_len = strnlen((const char *)(hdr + 345), 155);
            }
            if (prefix_len > 0) {
                memcpy(stack_name, hdr + 345, prefix_len);
                stack_name[prefix_len] = '/';
                memcpy(stack_name + prefix_len + 1, hdr, name_len);
                member_len = prefix_len + 1 + name_len;
                stack_name[member_len] = '\0';
            } else {
                memcpy(stack_name, hdr, name_len);
                member_len = name_len;
                stack_name[member_len] = '\0';
            }
            member = stack_name;
        }

        /* Validate control characters & raw safety. */
        for (size_t i = 0; i < member_len; i++) {
            unsigned char c = (unsigned char)member[i];
            if (c < 0x20 || c == 0x7f) {
                fprintf(stderr, "%s archive contains a control character in a member name\n", label);
                goto done;
            }
        }
        if (member_len == 0 || member_len >= MAX_MEMBER_PATH ||
            strcmp(member, "..") == 0 || member[0] == '/' ||
            (member_len >= 2 && isalpha((unsigned char)member[0]) && member[1] == ':') ||
            strncmp(member, "../", 3) == 0 || strstr(member, "/../") != NULL ||
            (member_len >= 3 && strcmp(member + member_len - 3, "/..") == 0) ||
            strchr(member, '\\') != NULL) {
            fprintf(stderr, "%s archive contains an unsafe member name: %s\n", label, member);
            goto done;
        }
        if ((strcmp(label, "cold-archive") == 0 || strcmp(label, "wal-archive") == 0) &&
            contains_storage_root_component(member, member_len)) {
            fprintf(stderr, "%s archive must not contain a host-local storage-root identity marker\n", label);
            goto done;
        }

        /* Canonicalize. */
        const char *canon_src = member;
        size_t canon_len = member_len;
        bool had_dot_prefix = false;
        if (strcmp(member, ".") == 0 || strcmp(member, "./") == 0) {
            canon_src = ".";
            canon_len = 1;
            had_dot_prefix = true;
        } else if (member_len >= 2 && member[0] == '.' && member[1] == '/') {
            canon_src = member + 2;
            canon_len = member_len - 2;
            had_dot_prefix = true;
        }

        char *canon_heap = NULL;
        char canon_stack[512];
        char *canonical = (canon_len < sizeof(canon_stack)) ? canon_stack : (canon_heap = (char *)malloc(canon_len + 1));
        if (!canonical) goto done;
        memcpy(canonical, canon_src, canon_len);
        canonical[canon_len] = '\0';

        if (canon_len == 0 || canonical[0] == '/' ||
            (canon_len >= 2 && isalpha((unsigned char)canonical[0]) && canonical[1] == ':') ||
            strcmp(canonical, "..") == 0 ||
            strncmp(canonical, "../", 3) == 0 || strstr(canonical, "/../") != NULL ||
            (canon_len >= 3 && strcmp(canonical + canon_len - 3, "/..") == 0) ||
            strncmp(canonical, "./", 2) == 0 || strstr(canonical, "//") != NULL ||
            strstr(canonical, "/./") != NULL ||
            (canon_len >= 2 && strcmp(canonical + canon_len - 2, "/.") == 0) ||
            strchr(canonical, '\\') != NULL) {
            fprintf(stderr, "%s archive contains a noncanonical member name: %s\n", label, member);
            free(canon_heap);
            goto done;
        }

        if (canon_len > 1 && canonical[canon_len - 1] == '/') {
            if (member_type != 'd') {
                fprintf(stderr, "%s archive contains a file with a directory alias: %s\n", label, member);
                free(canon_heap);
                goto done;
            }
            canonical[--canon_len] = '\0';
        }
        if (canon_len == 1 && canonical[0] == '.' && member_type != 'd') {
            fprintf(stderr, "%s archive contains a non-directory root alias\n", label);
            free(canon_heap);
            goto done;
        }

        int ins = pt_insert(&pt, canonical, canon_len, member_type);
        if (ins == 0) {
            fprintf(stderr, "%s archive contains duplicate or aliased member: %s\n", label, canonical);
            free(canon_heap);
            goto done;
        }
        if (ins < 0) {
            fputs("out of memory while indexing tar members\n", stderr);
            free(canon_heap);
            goto done;
        }

        /* Label-specific per-member layout enforcement. */
        if (strcmp(label, "oscar-state") == 0) {
            bool reserved = (strcmp(canonical, "archive") == 0 || strncmp(canonical, "archive/", 8) == 0 ||
                             strcmp(canonical, "backups") == 0 || strncmp(canonical, "backups/", 8) == 0);
            if (!reserved && !had_dot_prefix) {
                const char *after_first = strchr(canonical, '/');
                if (after_first != NULL) {
                    const char *stripped = after_first + 1;
                    if (strcmp(stripped, "archive") == 0 || strncmp(stripped, "archive/", 8) == 0 ||
                        strcmp(stripped, "backups") == 0 || strncmp(stripped, "backups/", 8) == 0 ||
                        contains_storage_root_component(stripped, strlen(stripped))) {
                        reserved = true;
                    }
                }
            }
            if (reserved) {
                fprintf(stderr, "oscar-state archive contains a reserved live-mount path: %s\n", canonical);
                free(canon_heap);
                goto done;
            }
        } else if (strcmp(label, "cold-archive") == 0) {
            if (!had_dot_prefix) {
                fprintf(stderr, "cold-archive member must use a leading './' prefix for --strip-components=1 extraction: %s\n", member);
                free(canon_heap);
                goto done;
            }
            if (!validate_cold_archive_member(canonical, canon_len, member_type)) {
                free(canon_heap);
                goto done;
            }
        } else if (strcmp(label, "wal-archive") == 0) {
            if (!validate_wal_archive_member(canonical, canon_len, member_type)) {
                free(canon_heap);
                goto done;
            }
        }

        /* Extract if allowlisted, otherwise stream-skip payload. */
        bool extract_this = al_matches(&extractor, canonical, canon_len);
        if (extract_this) {
            if (!al_extract_member(&extractor, canonical, member_type, size, &sr)) {
                fprintf(stderr, "%s archive allowlisted extraction failed for: %s\n", label, canonical);
                free(canon_heap);
                goto done;
            }
        } else if (size > 0) {
            if (!sr_skip_exact(&sr, size)) {
                fprintf(stderr, "%s archive is truncated inside member payload: %s\n", label, canonical);
                free(canon_heap);
                goto done;
            }
        }
        uint64_t pad = (TAR_BLOCK_SIZE - (size % TAR_BLOCK_SIZE)) % TAR_BLOCK_SIZE;
        if (pad > 0 && !sr_skip_exact(&sr, pad)) {
            fprintf(stderr, "%s archive is truncated in member padding: %s\n", label, canonical);
            free(canon_heap);
            goto done;
        }

        free(canon_heap);
        free(gnu_longname);
        gnu_longname = NULL;
        free(pax_path);
        pax_path = NULL;
        saw_pax_x = false;
        has_pax_size = false;
        pax_size = 0;
    }

    if (gnu_longname != NULL || saw_pax_x || pax_path != NULL || has_pax_size) {
        fprintf(stderr, "%s archive contains a dangling extended header at EOF\n", label);
        goto done;
    }
    if (pt.count == 0) {
        fprintf(stderr, "%s archive has no members\n", label);
        goto done;
    }
    if (!check_prefix_collisions(&pt, label)) {
        goto done;
    }
    if (strcmp(label, "deployment-secrets") == 0 && !validate_deployment_secrets_exact(&pt)) {
        goto done;
    }
    if (strcmp(label, "release-config") == 0 && !validate_release_config_exact(&pt)) {
        goto done;
    }

    rc = 0;

done:
    free(gnu_longname);
    free(pax_path);
    pt_free(&pt);
    al_free(&extractor);
    return rc;
}

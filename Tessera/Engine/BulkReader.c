#include "BulkReader.h"
#include <dirent.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <stdlib.h>
#include <sys/attr.h>
#include <sys/mman.h>
#include <sys/vnode.h>
#include <sys/stat.h>
#include <mach/mach_time.h>

// Opt-in per-syscall timing (see header). Off by default → zero overhead.
static int br_timing_enabled = 0;
static uint64_t br_open_ns = 0;
static uint64_t br_bulk_ns = 0;
static uint64_t br_close_ns = 0;
void br_set_timing(int enabled) {
    br_timing_enabled = enabled;
    if (enabled) { br_open_ns = 0; br_bulk_ns = 0; br_close_ns = 0; }
}
uint64_t br_get_open_ns(void)  { return br_open_ns; }
uint64_t br_get_bulk_ns(void)  { return br_bulk_ns; }
uint64_t br_get_close_ns(void) { return br_close_ns; }

static double br_timebase = 0.0;
static inline uint64_t br_now_ns(void) {
    if (br_timebase == 0.0) {
        mach_timebase_info_data_t tb; mach_timebase_info(&tb);
        br_timebase = (double)tb.numer / (double)tb.denom;
    }
    return (uint64_t)((double)mach_absolute_time() * br_timebase);
}

// Safe unaligned reads — getattrlistbulk packs data without guaranteed natural alignment
static inline uint32_t r32(const void *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static inline uint64_t r64(const void *p) { uint64_t v; memcpy(&v, p, 8); return v; }
static inline int32_t  ri32(const void *p) { int32_t  v; memcpy(&v, p, 4); return v; }
static inline int64_t  ri64(const void *p) { int64_t  v; memcpy(&v, p, 8); return v; }

static int br_parse_record(const char *ptr, const char *buf_end, const char *buf_start, BREntry *out) {
    uint32_t reclen = r32(ptr);
    if (reclen < 24 || ptr + reclen > buf_end) return 0; // stop parsing buffer

    uint32_t ret_common = r32(ptr + 4);
    uint32_t ret_file   = r32(ptr + 16);
    const char *field   = ptr + 24;

    out->name[0]    = '\0';
    out->type       = 0;
    out->devid      = 0;
    out->nlink      = 0;
    out->inode      = 0;
    out->alloc_size = 0;
    out->flags      = 0;
    out->mod_time   = 0;

    if (ret_common & ATTR_CMN_NAME) {
        int32_t  nameoff = ri32(field);
        uint32_t namelen = r32(field + 4);
        const char *namedata = field + nameoff;
        uint32_t copylen = (namelen > 1) ? namelen - 1 : 0;
        if (copylen > sizeof(out->name) - 1) copylen = sizeof(out->name) - 1;
        if (copylen > 0 &&
            nameoff >= 0 &&
            namedata >= buf_start && namedata < buf_end &&
            namedata + copylen <= buf_end) {
            memcpy(out->name, namedata, copylen);
            out->name[copylen] = '\0';
        }
        field += 8;
    }

    if (ret_common & ATTR_CMN_DEVID) {
        out->devid = r32(field);
        field += 4;
    }

    if (ret_common & ATTR_CMN_OBJTYPE) {
        out->type = r32(field);
        field += 4;
    }

    if (ret_common & ATTR_CMN_MODTIME) {
        int64_t sec  = ri64(field);
        int64_t nsec = ri64(field + 8);
        out->mod_time = sec * 1000000000LL + nsec;
        field += 16;
    }

    if (ret_common & ATTR_CMN_FLAGS) {
        out->flags = r32(field);
        field += 4;
    }

    if (ret_common & ATTR_CMN_FILEID) {
        out->inode = r64(field);
        field += 8;
    }

    if (ret_file & ATTR_FILE_LINKCOUNT) {
        out->nlink = r32(field);
        field += 4;
    }

    if (ret_file & ATTR_FILE_ALLOCSIZE) {
        out->alloc_size = ri64(field);
    }

    return (int)reclen;
}

static inline int br_should_skip_name(const char *name) {
    if (name[0] == '\0') return 1;
    if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) return 1;
    return 0;
}

static void br_init_attrlist(struct attrlist *alist) {
    memset(alist, 0, sizeof(*alist));
    alist->bitmapcount = ATTR_BIT_MAP_COUNT;
    alist->commonattr = (attrgroup_t)(ATTR_CMN_RETURNED_ATTRS |
                                      ATTR_CMN_NAME           |
                                      ATTR_CMN_DEVID          |
                                      ATTR_CMN_OBJTYPE        |
                                      ATTR_CMN_MODTIME        |
                                      ATTR_CMN_FLAGS          |
                                      ATTR_CMN_FILEID);
    alist->fileattr = (attrgroup_t)(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE);
}

static int br_ensure_capacity(BRDirBuffer *buf, int needed) {
    if (needed <= buf->capacity) return 1;
    int new_cap = buf->capacity > 0 ? buf->capacity * 2 : 2048;
    while (new_cap < needed) new_cap *= 2;
    size_t new_bytes = (size_t)new_cap * sizeof(BREntry);
    void *mem = mmap(NULL, new_bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) return 0;
    if (buf->count > 0) {
        memcpy(mem, buf->entries, (size_t)buf->count * sizeof(BREntry));
    }
    if (buf->heap_allocated && buf->entries) {
        munmap(buf->entries, (size_t)buf->capacity * sizeof(BREntry));
    }
    buf->entries = (BREntry *)mem;
    buf->capacity = new_cap;
    buf->heap_allocated = 1;
    return 1;
}

void br_free_dir_buffer(BRDirBuffer *buf) {
    if (buf && buf->heap_allocated && buf->entries) {
        munmap(buf->entries, (size_t)buf->capacity * sizeof(BREntry));
        buf->entries = NULL;
        buf->heap_allocated = 0;
    }
}

int br_scan_directory(const char *path, BREntry *out, int maxEntries,
                      void *readbuf, int readbuf_len) {
    if (!readbuf || readbuf_len <= 0) return -1;
    uint64_t _t0 = br_timing_enabled ? br_now_ns() : 0;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (br_timing_enabled) br_open_ns += br_now_ns() - _t0;
    if (fd < 0) return -1;

    struct attrlist alist;
    br_init_attrlist(&alist);

    char *buf = (char *)readbuf;
    const char *buf_end = buf + readbuf_len;
    int total = 0;

    while (total < maxEntries) {
        uint64_t _b0 = br_timing_enabled ? br_now_ns() : 0;
        int count = getattrlistbulk(fd, &alist, buf, (size_t)readbuf_len, 0);
        if (br_timing_enabled) br_bulk_ns += br_now_ns() - _b0;
        if (count <= 0) break;

        const char *ptr = buf;
        for (int i = 0; i < count && total < maxEntries; i++) {
            BREntry e;
            int reclen = br_parse_record(ptr, buf_end, buf, &e);
            if (reclen <= 0) break;
            if (!br_should_skip_name(e.name)) {
                out[total++] = e;
            }
            ptr += reclen;
        }
    }

    uint64_t _c0 = br_timing_enabled ? br_now_ns() : 0;
    close(fd);
    if (br_timing_enabled) br_close_ns += br_now_ns() - _c0;
    return total;
}

int br_scan_directory_all(const char *path,
                          BREntry *initial_entries, int initial_cap,
                          void *readbuf, int readbuf_len,
                          BRDirBuffer *out_buf) {
    if (!readbuf || readbuf_len <= 0 || !out_buf) return -1;
    out_buf->entries = initial_entries;
    out_buf->count = 0;
    out_buf->capacity = initial_cap;
    out_buf->heap_allocated = 0;

    uint64_t _t0 = br_timing_enabled ? br_now_ns() : 0;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (br_timing_enabled) br_open_ns += br_now_ns() - _t0;
    if (fd < 0) return -1;

    struct attrlist alist;
    br_init_attrlist(&alist);

    char *buf = (char *)readbuf;
    const char *buf_end = buf + readbuf_len;
    int error = 0;

    for (;;) {
        uint64_t _b0 = br_timing_enabled ? br_now_ns() : 0;
        int count = getattrlistbulk(fd, &alist, buf, (size_t)readbuf_len, 0);
        if (br_timing_enabled) br_bulk_ns += br_now_ns() - _b0;
        if (count < 0) {
            if (out_buf->count == 0) error = 1;
            break;
        }
        if (count == 0) break;

        if (!br_ensure_capacity(out_buf, out_buf->count + count)) {
            error = 1;
            break;
        }

        const char *ptr = buf;
        for (int i = 0; i < count; i++) {
            BREntry *dst = &out_buf->entries[out_buf->count];
            int reclen = br_parse_record(ptr, buf_end, buf, dst);
            if (reclen <= 0) break;
            if (!br_should_skip_name(dst->name)) {
                out_buf->count++;
            }
            ptr += reclen;
        }
    }

    uint64_t _c0 = br_timing_enabled ? br_now_ns() : 0;
    close(fd);
    if (br_timing_enabled) br_close_ns += br_now_ns() - _c0;

    if (error) {
        br_free_dir_buffer(out_buf);
        return -1;
    }
    return out_buf->count;
}

int br_scan_directory_fallback(const char *path,
                               BREntry *initial_entries, int initial_cap,
                               BRDirBuffer *out_buf) {
    if (!out_buf) return -1;
    out_buf->entries = initial_entries;
    out_buf->count = 0;
    out_buf->capacity = initial_cap;
    out_buf->heap_allocated = 0;

    DIR *dir = opendir(path);
    if (!dir) return -1;
    int dfd = dirfd(dir);

    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        if (br_should_skip_name(ent->d_name)) continue;

        struct stat sb;
        if (fstatat(dfd, ent->d_name, &sb, AT_SYMLINK_NOFOLLOW) != 0) continue;

        if (!br_ensure_capacity(out_buf, out_buf->count + 1)) {
            closedir(dir);
            br_free_dir_buffer(out_buf);
            return -1;
        }

        BREntry *dst = &out_buf->entries[out_buf->count++];
        size_t len = strlen(ent->d_name);
        if (len > sizeof(dst->name) - 1) len = sizeof(dst->name) - 1;
        memcpy(dst->name, ent->d_name, len);
        dst->name[len] = '\0';

        mode_t mode = sb.st_mode & S_IFMT;
        if (mode == S_IFLNK)      dst->type = BR_TYPE_LNK;
        else if (mode == S_IFDIR) dst->type = BR_TYPE_DIR;
        else if (mode == S_IFREG) dst->type = BR_TYPE_REG;
        else                      dst->type = 0;

        dst->inode      = (uint64_t)sb.st_ino;
        dst->devid      = (uint32_t)sb.st_dev;
        dst->nlink      = (uint32_t)sb.st_nlink;
        dst->alloc_size = (int64_t)sb.st_blocks * 512;
        dst->flags      = sb.st_flags;
        dst->mod_time   = (int64_t)sb.st_mtimespec.tv_sec * 1000000000LL + (int64_t)sb.st_mtimespec.tv_nsec;
    }

    closedir(dir);
    return out_buf->count;
}

// Use libarchive in process. Archive inputs never select an external filter or program.
static struct archive *reader(void) {
    struct archive *a = archive_read_new();
    archive_read_support_format_tar(a);
    archive_read_support_format_zip(a);
    archive_read_support_format_ar(a);
    archive_read_support_filter_gzip(a);
    archive_read_support_filter_bzip2(a);
    archive_read_support_filter_xz(a);
    archive_read_support_filter_zstd(a);
    return a;
}
static int safe(const char *p) {
#ifdef _WIN32
    if (strchr(p, '\\') || strchr(p, ':'))
        return 0;
#endif
    return *p != '/' && !strchr(p, '\n') && !strchr(p, '\r') && strcmp(p, "..") && strncmp(p, "../", 3) &&
           !strstr(p, "/../") && !(strlen(p) >= 3 && !strcmp(p + strlen(p) - 3, "/.."));
}
// The first four modes read upstream archives. The last three only accept
// canonical snapshots (including v3 cache records) produced by thorn_pack.
enum { UNPACK_PLAIN, UNPACK_STRIP, UNPACK_PREFIX, UNPACK_DEB, UNPACK_RECORD, UNPACK_TREE, UNPACK_SYSROOT };
#define MAX_TREE_BYTES (16ULL << 30)
#define MAX_TREE_ENTRIES 1000000
#define MAX_TREE_NAMES (256U << 20)

// Debian bootstrap archives hold an inner data.tar.*. Fold usr/{bin,lib} and
// {bin,lib} into one prefix, excluding configuration, docs and install scripts.
static const char *member(const char *p, int mode, const char *prefix) {
    while (!strncmp(p, "./", 2))
        p += 2;
    if (mode == UNPACK_DEB) {
        if (!strncmp(p, "usr/", 4))
            p += 4;
        if (!strncmp(p, "bin/", 4) || !strncmp(p, "lib/", 4) || !strncmp(p, "lib64/", 6) ||
            !strncmp(p, "include/", 8) ||
            (!strncmp(p, "share/", 6) && strncmp(p, "share/doc/", 10) && strncmp(p, "share/man/", 10) &&
             strncmp(p, "share/locale/", 13)))
            return p;
        return NULL;
    }
    if (mode == UNPACK_STRIP) {
        const char *slash = strchr(p, '/');
        return slash ? slash + 1 : NULL;
    }
    if (mode == UNPACK_PLAIN || mode >= UNPACK_RECORD)
        return p;
    size_t len = strlen(prefix);
    return !strncmp(p, prefix, len) && p[len] == '/' ? p + len + 1 : NULL;
}
// A Linux canonical link must name a store tree. Blood then checks the
// referenced ID against the record's declared inputs before publication.
static int store_link(const char *path) {
    if (strspn(path, "0123456789abcdef") != 64 || path[64] != '-')
        return 0;
    const char *name = path + 65;
    size_t n = strspn(name, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_0123456789-");
    return n && n <= 64 && *name != '-' && (*name < '0' || *name > '9') &&
           (!strncmp(name + n, "/files/", 7) || !strncmp(name + n, "/portable/", 10)) && safe(path);
}

// The Debian loader and development symlinks are absolute within the Linux
// sysroot. Permit only the loader itself and versioned counterparts of the
// same library, never an arbitrary absolute target or a directory.
static int sysroot_link(const char *rel, const char *target) {
    const char *lib = "/lib/x86_64-linux-gnu/";
    if (strncmp(target, lib, strlen(lib)))
        return 0;
    target += strlen(lib);
    if (!strcmp(rel, "out/lib64/ld-linux-x86-64.so.2"))
        return !strcmp(target, "ld-linux-x86-64.so.2");
    if (strncmp(rel, "out", 3) || strncmp(rel + 3, lib, strlen(lib)))
        return 0;
    const char *name = rel + 3 + strlen(lib);
    size_t n = strlen(name);
    return n > 6 && !strncmp(name, "lib", 3) && !strchr(name, '/') && !strcmp(name + n - 3, ".so") &&
           !strncmp(name, target, n) && target[n] == '.' && target[n + 1] &&
           strspn(target + n + 1, "0123456789") == strlen(target + n + 1);
}

static int snapshot_link(const char *rel, const char *target, int mode, const char *prefix) {
    if (!target || !*target || strlen(target) >= PATH_MAX || strpbrk(target, "\r\n"))
        return 0;
    if (*target == '/') {
        if (mode == UNPACK_TREE)
            return 0;
        if (mode == UNPACK_SYSROOT && sysroot_link(rel, target))
            return 1;
        size_t n = strlen(prefix);
        return !strncmp(target, prefix, n) && target[n] == '/' && store_link(target + n + 1);
    }
    // Only leading ".." components may ascend. Otherwise a previous symlink
    // in the target can change the meaning of a later ".." under our feet.
    size_t depth = 0, up = 0;
    for (const char *p = rel; *p; p++)
        depth += *p == '/';
    while (!strncmp(target, "../", 3) || !strncmp(target, "./", 2)) {
        int parent = target[1] == '.';
        up += parent;
        target += parent ? 3 : 2;
    }
    if (!strcmp(target, ".."))
        return up < depth;
    if (up <= depth)
        return safe(target);
    // files/<slot>/... -> ../../.../<sibling>/files/<slot>/...
    return mode != UNPACK_TREE && up == depth + 2 && store_link(target);
}

// Extracted paths of one archive. Only upstream archives may repeat a directory.
struct seen {
    char **keys;
    size_t cap, len;
#ifndef _WIN32
    int root;
    struct dir_mode {
        char *path;
        mode_t mode;
    } *dirs;
    size_t ndirs, capacity;
#endif
};
static size_t seen_slot(struct seen *s, const char *key) {
    size_t h = 14695981039346656037ULL;
    for (const char *p = key + 1; *p; p++)
        h = (h ^ (unsigned char)*p) * 1099511628211ULL;
    for (h &= s->cap - 1; s->keys[h] && strcmp(s->keys[h] + 1, key + 1); h = (h + 1) & (s->cap - 1))
        ;
    return h;
}
static int seen_add(struct seen *s, const char *rel, int dir, int strict) {
    if (s->len * 2 >= s->cap) {
        struct seen grown = *s;
        grown.cap = s->cap ? s->cap * 2 : 1024;
        grown.keys = calloc(grown.cap, sizeof *grown.keys);
        if (!grown.keys)
            return fail("out of memory");
        for (size_t i = 0; i < s->cap; i++)
            if (s->keys[i])
                grown.keys[seen_slot(&grown, s->keys[i])] = s->keys[i];
        free(s->keys);
        *s = grown;
    }
    char key[PATH_MAX + 1];
    size_t n = strlen(rel);
    while (n > 1 && rel[n - 1] == '/')
        n--;
    snprintf(key, sizeof key, "%c%.*s", dir ? 'd' : 'f', (int)n, rel);
    if (strict) {
        // thorn_pack emits each directory before its children. Requiring it
        // here excludes implicit directories, aliases and symlink parents.
        char *slash = strrchr(key + 1, '/');
        if (slash) {
            *slash = 0;
            const char *parent = s->keys[seen_slot(s, key)];
            if (!parent || parent[0] != 'd')
                return fail("invalid snapshot parent: %s", key + 1);
            *slash = '/';
        }
    }
    size_t slot = seen_slot(s, key);
    if (s->keys[slot])
        return !strict && dir && s->keys[slot][0] == 'd' ? 0 : fail("duplicate archive entry: %s", key + 1);
    if (!(s->keys[slot] = strdup(key)))
        return fail("out of memory");
    s->len++;
    return 0;
}
// Comparing archive names alone would miss case and Unicode collisions on
// the receiving filesystem. NO_OVERWRITE can silently skip such an entry.
static int fresh_member(const char *file) {
#ifdef _WIN32
    wchar_t *path = win_wide_path(file);
    if (!path)
        return 0;
    DWORD attr = GetFileAttributesW(path), err = GetLastError();
    free(path);
    return attr == INVALID_FILE_ATTRIBUTES && err == ERROR_FILE_NOT_FOUND;
#else
    struct stat st;
    return lstat(file, &st) != 0 && errno == ENOENT;
#endif
}
#ifndef _WIN32
// archive_write_disk probes umask(0), changing the embedding process's mask.
// Keep libarchive's decoder, but create entries relative to a private root.
// Never follow a symlink on either side of a hardlink or in a parent path.
static int member_parent(int root, char *path, char **leaf, int create) {
    size_t n = strlen(path);
    while (n && path[n - 1] == '/')
        path[--n] = 0;
    int fd = fcntl(root, F_DUPFD_CLOEXEC, 0);
    for (char *slash; fd >= 0 && (slash = strchr(path, '/')); path = slash + 1) {
        *slash = 0;
        if (!*path || !strcmp(path, "."))
            continue;
        int flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
        int next = openat(fd, path, flags);
        if (next < 0 && errno == ENOENT && create && !mkdirat(fd, path, 0755) && !fchmodat(fd, path, 0755, 0))
            next = openat(fd, path, flags);
        int err = errno;
        close(fd);
        fd = next;
        errno = err;
    }
    *leaf = path;
    return fd;
}
// Keep directories accessible until their contents have been written, then
// apply final modes to descendants first. Strict records can contain 0555 dirs.
static int dir_order(const void *a, const void *b) {
    return strcmp(((const struct dir_mode *)b)->path, ((const struct dir_mode *)a)->path);
}
static int defer_mode(struct seen *s, const char *rel, mode_t mode) {
    if (s->ndirs == s->capacity) {
        size_t cap = s->capacity ? 2 * s->capacity : 64;
        struct dir_mode *dirs = realloc(s->dirs, cap * sizeof *dirs);
        if (!dirs)
            return fail("out of memory");
        s->dirs = dirs;
        s->capacity = cap;
    }
    char *path = strdup(rel);
    if (!path)
        return fail("out of memory");
    s->dirs[s->ndirs++] = (struct dir_mode){path, mode};
    return 0;
}
static int write_member(struct seen *s, struct archive *a, const char *rel, int type, mode_t perm,
                        la_int64_t size, const char *sym, const char *hard, int strict) {
    char path[PATH_MAX], *name;
    strcpy(path, rel); // bounded and validated by extract()
    int parent = member_parent(s->root, path, &name, !strict);
    if (parent < 0)
        return fail("archive parent of %s: %s", rel, strerror(errno));
    int rc = 0, created;
    if (hard) {
        char target[PATH_MAX], *base;
        strcpy(target, hard);
        int from = member_parent(s->root, target, &base, 0);
        struct stat st;
        if (from < 0 || size || fstatat(from, base, &st, AT_SYMLINK_NOFOLLOW) || !S_ISREG(st.st_mode)) {
            if (from >= 0)
                close(from);
            close(parent);
            return fail("invalid hardlink: %s", rel);
        }
        created = linkat(from, base, parent, name, 0);
        int err = errno;
        close(from);
        errno = err;
    } else if (type == AE_IFDIR) {
        created = mkdirat(parent, name, 0755);
        if (!created && fchmodat(parent, name, 0755, 0))
            rc = fail("chmod %s: %s", rel, strerror(errno));
        if (!created && !rc && perm != 0755)
            rc = defer_mode(s, rel, perm);
    } else if (type == AE_IFLNK) {
        created = symlinkat(sym, parent, name);
    } else {
        int fd = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        created = fd;
        if (fd >= 0) {
            if (archive_read_data_into_fd(a, fd) != ARCHIVE_OK)
                rc = fail("extracting %s: %s", rel, archive_error_string(a));
            // A final hole in a sparse archive member need not issue a write.
            else if (ftruncate(fd, size) || fchmod(fd, perm))
                rc = fail("extracting %s: %s", rel, strerror(errno));
            if (close(fd) && !rc)
                rc = fail("closing %s: %s", rel, strerror(errno));
        }
    }
    // Preserve NO_OVERWRITE when composing multiple upstream archives.
    if (created < 0 && (strict || (errno != EEXIST && errno != EISDIR)))
        rc = fail("extracting %s: %s", rel, strerror(errno));
    close(parent);
    return rc;
}
#endif

static int extract(struct archive *a, const char *dest, int mode, const char *prefix, struct seen *seen, char **top) {
    struct archive_entry *e;
    int rc, count = 0, entries = 0, strict = mode >= UNPACK_RECORD, root_seen = 0;
    unsigned long long remaining = MAX_TREE_BYTES;
    size_t names_left = MAX_TREE_NAMES;
    while ((rc = archive_read_next_header(a, &e)) == ARCHIVE_OK) {
        const char *name = archive_entry_pathname(e);
        mode_t type = archive_entry_filetype(e);
        la_int64_t size = archive_entry_size(e);
        const char *sym = archive_entry_symlink(e);
        if (++entries > MAX_TREE_ENTRIES || size < 0 || (unsigned long long)size > remaining ||
            (type == AE_IFREG && !archive_entry_size_is_set(e)))
            return fail("archive exceeds entry or expanded size limit");
        remaining -= (unsigned long long)size;
        if (sym) {
            size_t length = strlen(sym);
            if (length >= PATH_MAX || length > remaining)
                return fail("archive symlink exceeds size limit");
            remaining -= length;
        }
        if (!name || strlen(name) >= PATH_MAX || strlen(name) > names_left)
            return fail("archive path too long");
        names_left -= strlen(name);
        unsigned depth = 0;
        for (const char *p = name; *p; p++)
            if (*p == '/' && ++depth > 128)
                return fail("archive path too deep");
        if (!safe(name))
            return fail("invalid archive path: %s", name);
        const char *rel = member(name, mode, prefix);
        if (!rel)
            continue;
        if (strict && (archive_entry_hardlink(e) || archive_entry_sparse_count(e) || !!sym != (type == AE_IFLNK) ||
                       (*rel && type != AE_IFDIR && rel[strlen(rel) - 1] == '/') ||
                       strstr(rel, "//") || strstr(rel, "/./") ||
                       (strlen(rel) >= 2 && !strcmp(rel + strlen(rel) - 2, "/."))))
            return fail("invalid snapshot entry: %s", name);
        if (!*rel || !strcmp(rel, ".")) {
            if (strict && (type != AE_IFDIR || root_seen))
                return fail("invalid snapshot root");
            root_seen = 1;
            continue;
        }
        if (!safe(rel))
            return fail("invalid archive path");
        if (type != AE_IFREG && type != AE_IFDIR && type != AE_IFLNK && !archive_entry_hardlink(e))
            return fail("unsupported entry: %s", name);
        if (strict && sym && !snapshot_link(rel, sym, mode, prefix))
            return fail("unsafe snapshot symlink: %s", name);
        if (mode == UNPACK_STRIP) {
            const char *p = name;
            while (!strncmp(p, "./", 2))
                p += 2;
            size_t n = strcspn(p, "/");
            if (!*top && !(*top = strndup(p, n)))
                return fail("out of memory");
            if (strlen(*top) != n || strncmp(*top, p, n))
                return fail("archive has more than one top-level directory: %s and %.*s", *top, (int)n, p);
        }
        if (seen_add(seen, rel, type == AE_IFDIR, strict))
            return -1;
        char file[PATH_MAX];
        if (snprintf(file, sizeof file, "%s/%s", dest, rel) >= (int)sizeof file)
            return fail("archive path too long");
        if (strict) {
            size_t n = strlen(file);
            if (file[n - 1] == '/')
                file[n - 1] = 0;
            if (!fresh_member(file))
                return fail("colliding snapshot path: %s", name);
        }
        mode_t perm = archive_entry_perm(e) & 0777;
        if (mode != UNPACK_PLAIN && !strict)
            perm = type == AE_IFDIR ? 0755 : (perm & 0111 ? 0755 : 0644);
        const char *link = NULL;
        if (archive_entry_hardlink(e)) {
            link = member(archive_entry_hardlink(e), mode, prefix);
            char target[PATH_MAX];
            if (!link || !safe(link) ||
                snprintf(target, sizeof target, "%s/%s", dest, link) >= (int)sizeof target)
                return fail("invalid hardlink");
#ifdef _WIN32
            archive_entry_set_hardlink(e, target);
#endif
        }
#ifdef _WIN32
        archive_entry_set_pathname(e, file);
        archive_entry_set_perm(e, perm);
        if (archive_read_extract(a, e,
                                 ARCHIVE_EXTRACT_SECURE_SYMLINKS | ARCHIVE_EXTRACT_SECURE_NODOTDOT |
                                     ARCHIVE_EXTRACT_PERM | ARCHIVE_EXTRACT_NO_OVERWRITE) != ARCHIVE_OK)
            return fail("extracting %s: %s", file, archive_error_string(a));
#else
        if (write_member(seen, a, rel, type, perm, size, sym, link, strict))
            return -1;
#endif
        count++;
    }
    if (rc != ARCHIVE_EOF)
        return fail("reading archive: %s", archive_error_string(a));
    if (!count && mode == UNPACK_PREFIX)
        return fail("archive has no entries under %s", prefix);
    if (!count && mode != UNPACK_PLAIN && mode != UNPACK_TREE)
        return fail("archive has no entries");
    return 0;
}
static int unpack(struct archive *a, const char *dest, int mode, const char *prefix) {
    struct seen seen = {0};
    char *top = NULL;
#ifndef _WIN32
    seen.root = open(dest, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (seen.root < 0)
        return fail("opening %s: %s", dest, strerror(errno));
#endif
    int rc = extract(a, dest, mode, prefix, &seen, &top);
#ifndef _WIN32
    if (seen.ndirs > 1)
        qsort(seen.dirs, seen.ndirs, sizeof *seen.dirs, dir_order);
    for (size_t i = 0; i < seen.ndirs; i++) {
        struct dir_mode d = seen.dirs[i];
        if (!rc && fchmodat(seen.root, d.path, d.mode, 0))
            rc = fail("chmod %s: %s", d.path, strerror(errno));
        free(d.path);
    }
    free(seen.dirs);
    close(seen.root);
#endif
    for (size_t i = 0; i < seen.cap; i++)
        free(seen.keys[i]);
    free(seen.keys);
    free(top);
    return rc;
}
// Stream a .deb's data.tar.* straight out of the outer ar archive.
struct inner {
    struct archive *outer;
    char buf[65536];
};
static la_ssize_t inner_read(struct archive *a, void *ctx, const void **buf) {
    struct inner *in = ctx;
    la_ssize_t n = archive_read_data(in->outer, in->buf, sizeof in->buf);
    if (n < 0)
        archive_set_error(a, EIO, "%s", archive_error_string(in->outer));
    *buf = in->buf;
    return n;
}
static int unpack_deb(struct archive *a, const char *path, const char *dest) {
    struct archive_entry *e;
    int rc, entries = 0;
    unsigned long long remaining = MAX_TREE_BYTES;
    while ((rc = archive_read_next_header(a, &e)) == ARCHIVE_OK) {
        const char *name = archive_entry_pathname(e);
        la_int64_t size = archive_entry_size(e);
        if (!name || strlen(name) >= PATH_MAX || ++entries > MAX_TREE_ENTRIES ||
            size < 0 || (unsigned long long)size > remaining)
            return fail("invalid or oversized Debian archive");
        remaining -= (unsigned long long)size;
        if (strncmp(name, "data.tar", 8))
            continue;
        struct inner *in = malloc(sizeof *in);
        if (!in)
            return fail("out of memory");
        in->outer = a;
        struct archive *data = reader();
        rc = archive_read_open(data, in, NULL, inner_read, NULL) != ARCHIVE_OK
                 ? fail("opening data archive in %s: %s", path, archive_error_string(data))
                 : unpack(data, dest, UNPACK_DEB, "");
        archive_read_free(data);
        free(in);
        return rc;
    }
    return rc == ARCHIVE_EOF ? fail("no data archive in %s", path) : fail("reading %s: %s", path, archive_error_string(a));
}
int thorn_unpack(const char *path, const char *dest, int mode, const char *prefix) {
    int strict = mode >= UNPACK_RECORD;
    if (mode < UNPACK_PLAIN || mode > UNPACK_SYSROOT || (mode == UNPACK_PREFIX || strict) != !!*prefix)
        return fail("invalid unpack mode");
    struct archive *a = strict ? archive_read_new() : reader();
    if (strict && (archive_read_support_format_tar(a) != ARCHIVE_OK ||
                   archive_read_support_filter_zstd(a) != ARCHIVE_OK)) {
        archive_read_free(a);
        return fail("tar.zst support unavailable");
    }
    int rc = archive_read_open_filename(a, path, 65536) != ARCHIVE_OK
                 ? fail("opening %s: %s", path, archive_error_string(a))
             : strict && (archive_filter_count(a) != 2 || archive_filter_code(a, 0) != ARCHIVE_FILTER_ZSTD)
                 ? fail("expected tar.zst snapshot")
             : mode == UNPACK_DEB ? unpack_deb(a, path, dest)
                                  : unpack(a, dest, mode, prefix);
    archive_read_free(a);
    return rc;
}
int thorn_unpack_runtime(const char *dest) {
    struct archive *a = reader();
    int rc = archive_read_open_memory(a, runtime_start, runtime_end - runtime_start) != ARCHIVE_OK
                 ? fail("opening embedded runtime: %s", archive_error_string(a))
                 : unpack(a, dest, UNPACK_PLAIN, "");
    archive_read_free(a);
    return rc;
}
// SOURCE streams exactly the archive PACK would see after a normalized COPY.
// In particular, the root .git entry disappears while nested ones remain.
enum { COPY, MERGE, SEAL, REMOVE, PACK, SOURCE };

// Bytewise on both platforms. A '*' can consume only the current segment.
// Backtrack to the last star without recursion or a host glob implementation.
static int source_match(const char *path, const char *p, const char *end) {
    const char *star = NULL, *retry = NULL;
    while (*path) {
        if (p < end && *p == '*') {
            star = ++p;
            retry = path;
        } else if (p < end && *p == *path) {
            if (*path == '/')
                star = NULL;
            path++;
            p++;
        } else if (star && *retry != '/') {
            p = star;
            path = ++retry;
        } else
            return 0;
    }
    while (p < end && *p == '*')
        p++;
    return p == end;
}

// Blood validates and joins the patterns with newlines. Only slashless
// wildcards match at any depth. All other paths start at the source root.
static int source_excluded(const char *rel, const char *patterns) {
    if (!*rel)
        return 0;
    if (!strcmp(rel, ".git"))
        return 1;
    if (!*patterns)
        return 0;
    const char *slash = strrchr(rel, '/');
    for (const char *p = patterns; *p;) {
        const char *end = p + strcspn(p, "\n");
        int name_only = slash && memchr(p, '*', end - p) && !memchr(p, '/', end - p);
        if (source_match(name_only ? slash + 1 : rel, p, end))
            return 1;
        p = *end ? end + 1 : end;
    }
    return 0;
}

#ifdef _WIN32
#include "archive_win.c"
#else
static int order(const FTSENT **a, const FTSENT **b) { return strcmp((*a)->fts_name, (*b)->fts_name); }
static int file_copy(const char *src, const char *dst, int mode) {
    int in = open(src, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (in < 0)
        return fail("copy %s: %s", src, strerror(errno));
    int out = open(dst, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode), err = out < 0 ? errno : 0;
    char buf[65536];
    while (!err) {
        ssize_t n = read(in, buf, sizeof buf);
        if (!n)
            break;
        if (n < 0 && errno != EINTR)
            err = errno;
        for (ssize_t off = 0, w; n > 0 && off < n && !err; off += w)
            if ((w = write(out, buf + off, n - off)) < 0) {
                if (errno != EINTR)
                    err = errno;
                w = 0;
            }
    }
    close(in);
    // A caller's umask must never change source identities.
    if (!err && fchmod(out, mode))
        err = errno;
    if (out >= 0 && close(out) && !err)
        err = errno;
    return err ? fail("copy %s to %s: %s", src, dst, strerror(err)) : 0;
}
// One physical walk for copying, composing a tool prefix, sealing and deleting.
// Do not follow symlinks, including at collisions when joining two tool trees.
static int walk(const char *src, const char *dst, int op, struct archive *out, const char *patterns) {
    char *paths[] = {(char *)src, NULL};
    FTS *tree = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, order);
    if (!tree)
        return fail("%s: %s", src, strerror(errno));
    int rc = 0;
    size_t len = strlen(src);
    FTSENT *p;
    while ((errno = 0, p = fts_read(tree))) {
        const char *path = p->fts_path, *rel = path + len;
        if (*rel == '/')
            rel++;
        char to[PATH_MAX], target[PATH_MAX];
        if ((op == COPY || op == SOURCE) && p->fts_info != FTS_DP && source_excluded(rel, patterns)) {
            if (p->fts_info == FTS_D && fts_set(tree, p, FTS_SKIP)) {
                rc = fail("skipping %s: %s", path, strerror(errno));
                break;
            }
            continue;
        }
        if (p->fts_info == FTS_ERR || p->fts_info == FTS_DNR || p->fts_info == FTS_NS) {
            rc = fail("reading %s: %s", path, strerror(p->fts_errno));
            break;
        }
        if (op == REMOVE) {
            if (p->fts_info == FTS_D)
                chmod(path, 0700);
            else if (remove(path)) {
                rc = fail("remove %s: %s", path, strerror(errno));
                break;
            }
            continue;
        }
        if (p->fts_info == FTS_DP)
            continue;
        int dir = p->fts_info == FTS_D, sym = p->fts_info == FTS_SL || p->fts_info == FTS_SLNONE;
        if (!dir && !sym && p->fts_info != FTS_F) {
            rc = fail("not a regular file: %s", path);
            break;
        }
        int mode = dir || (p->fts_statp->st_mode & 0111) ? 0755 : 0644;
        if (op == SEAL) {
            if (!sym && chmod(path, mode & 0555)) {
                rc = fail("chmod %s", path);
                break;
            }
            continue;
        }
        if (sym) {
            ssize_t n = readlink(path, target, sizeof target - 1);
            if (n < 0) {
                rc = fail("readlink %s", path);
                break;
            }
            target[n] = 0;
        }
        if (op == PACK || op == SOURCE) {
            if (!*rel)
                continue;
            struct archive_entry *e = archive_entry_new();
            archive_entry_set_pathname(e, rel);
            archive_entry_set_filetype(e, dir ? AE_IFDIR : sym ? AE_IFLNK : AE_IFREG);
            archive_entry_set_perm(e, sym ? 0777 : op == SOURCE ? mode : p->fts_statp->st_mode & 0777);
            archive_entry_set_mtime(e, 0, 0);
            if (sym)
                archive_entry_set_symlink(e, target);
            if (!sym && !dir)
                archive_entry_set_size(e, p->fts_statp->st_size);
            if (archive_write_header(out, e) != ARCHIVE_OK)
                rc = fail("packing %s: %s", path, archive_error_string(out));
            archive_entry_free(e);
            if (!rc && !dir && !sym) {
                int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
                char buf[65536];
                if (fd < 0) {
                    rc = fail("reading %s: %s", path, strerror(errno));
                    break;
                }
                off_t left = p->fts_statp->st_size;
                for (;;) {
                    ssize_t n = read(fd, buf, sizeof buf);
                    if (n < 0 && errno == EINTR)
                        continue;
                    if (n < 0) {
                        rc = fail("reading %s: %s", path, strerror(errno));
                        break;
                    }
                    if (n > left || (!n && left)) {
                        rc = fail("file changed while packing %s", path);
                        break;
                    }
                    if (!n)
                        break;
                    if (archive_write_data(out, buf, n) != n) {
                        rc = fail("writing archive");
                        break;
                    }
                    left -= n;
                }
                close(fd);
            }
            if (rc)
                break;
            continue;
        }
        if (snprintf(to, sizeof to, "%s%s%s", dst, *rel ? "/" : "", rel) >= (int)sizeof to) {
            rc = fail("path too long");
            break;
        }
        if (dir) {
            struct stat st;
            int made = mkdir(to, 0755) == 0;
            if (!made && (errno != EEXIST || lstat(to, &st) || !S_ISDIR(st.st_mode))) {
                rc = fail("directory conflict: %s", to);
                break;
            }
            if (made && op == COPY && chmod(to, 0755)) {
                rc = fail("chmod %s: %s", to, strerror(errno));
                break;
            }
        } else if (sym)
            rc = thorn_link(target, to);
        else if (op == MERGE) {
            if (link(path, to))
                rc = fail("tool file conflict: %s", to);
        } else
            rc = file_copy(path, to, mode);
        if (rc)
            break;
    }
    if (!p && errno)
        rc = fail("walking %s: %s", src, strerror(errno));
    if (fts_close(tree) && !rc)
        rc = fail("closing %s: %s", src, strerror(errno));
    return rc;
}
#endif
int thorn_copy_filtered(const char *src, const char *dst, const char *patterns) { return walk(src, dst, COPY, NULL, patterns); }
int thorn_copy(const char *src, const char *dst) { return thorn_copy_filtered(src, dst, ""); }
int thorn_merge(const char *src, const char *dst) { return walk(src, dst, MERGE, NULL, ""); }
int thorn_seal(const char *src) { return walk(src, "", SEAL, NULL, ""); }
int thorn_remove(const char *src) { return walk(src, "", REMOVE, NULL, ""); }
static la_ssize_t hash_write(struct archive *a, void *ctx, const void *buf, size_t len) {
    (void)a;
    return sha_update((struct sha_ctx *)ctx, buf, len) ? (la_ssize_t)len : -1;
}
static const char *pack_tree(const char *src, const char *dst, int op, const char *patterns) {
    struct archive *out = archive_write_new();
    struct sha_ctx ctx = {0};
    unsigned char d[32];
    archive_write_set_format_pax_restricted(out);
    archive_write_set_bytes_in_last_block(out, 1);
    int rc = 0;
    if (*dst) {
        if (archive_write_add_filter_zstd(out) || archive_write_open_filename(out, dst))
            rc = fail("opening %s: %s", dst, archive_error_string(out));
    } else if (!sha_init(&ctx) || archive_write_open(out, &ctx, NULL, hash_write, NULL))
        rc = fail("initializing tree digest");
    if (!rc)
        rc = walk(src, "", op, out, patterns);
    if (archive_write_close(out) != ARCHIVE_OK && !rc)
        rc = fail("closing archive: %s", archive_error_string(out));
    archive_write_free(out);
    if (!*dst && !rc && !sha_final(&ctx, d))
        rc = fail("hashing tree");
    sha_free(&ctx);
    return rc ? NULL : *dst ? thorn_sha(dst) : hex(d);
}
const char *thorn_pack(const char *src, const char *dst) { return pack_tree(src, dst, PACK, ""); }
const char *thorn_digest_source_filtered(const char *src, const char *patterns) { return pack_tree(src, "", SOURCE, patterns); }
const char *thorn_digest_source(const char *src) { return thorn_digest_source_filtered(src, ""); }
const char *thorn_pack_source(const char *src, const char *dst) { return pack_tree(src, dst, SOURCE, ""); }

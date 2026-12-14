#import "IRArchive.h"
#import "libarchive_abi.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static NSError *IRErr(NSString *message) {
    return [NSError errorWithDomain:@"com.yuki1018.irewind.archive"
                               code:errno ? errno : EIO
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

/* Reject absolute paths and any ".." component before touching the disk. */
static BOOL IRSafeRelativePath(NSString *path, NSString **out) {
    if (path.length == 0) return NO;
    if ([path hasPrefix:@"/"]) return NO;
    NSArray<NSString *> *parts = [path pathComponents];
    for (NSString *p in parts) {
        if ([p isEqualToString:@".."]) return NO;
        if ([p isEqualToString:@"/"]) return NO;
    }
    *out = [path stringByStandardizingPath];
    return (*out).length > 0;
}

@implementation IRArchive

+ (BOOL)extractZipAtPath:(NSString *)zipPath
             toDirectory:(NSString *)directory
                   error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtPath:directory
       withIntermediateDirectories:YES
                        attributes:nil
                             error:error]) {
        return NO;
    }

    struct archive *a = archive_read_new();
    if (!a) {
        if (error) *error = IRErr(@"archive_read_new failed");
        return NO;
    }
    archive_read_support_filter_all(a);
    archive_read_support_format_zip(a);

    if (archive_read_open_filename(a, zipPath.fileSystemRepresentation, 16384) != IR_ARCHIVE_OK) {
        if (error) *error = IRErr(@"cannot open archive");
        archive_read_free(a);
        return NO;
    }

    BOOL ok = YES;
    /* Heap, not stack: GCD worker threads have ~512KB of stack, and a
     * 64KB frame here (plus Foundation's own) is how large apps used
     * to blow it during helper creation. */
    char *buf = malloc(65536);
    if (!buf) {
        if (error) *error = IRErr(@"out of memory");
        archive_read_close(a);
        archive_read_free(a);
        return NO;
    }
    struct archive_entry *entry = NULL;
    NSError *pendingError = nil;
    while (ok && archive_read_next_header(a, &entry) == IR_ARCHIVE_OK) {
      @autoreleasepool {
        const char *raw = archive_entry_pathname(entry);
        NSString *rel = raw ? [NSString stringWithUTF8String:raw] : nil;
        NSString *safe = nil;
        if (!rel || !IRSafeRelativePath(rel, &safe)) {
            archive_read_data_skip(a);
            continue;
        }

        NSString *dest = [directory stringByAppendingPathComponent:safe];
        unsigned int type = archive_entry_filetype(entry);

        if (type == S_IFDIR) {
            [fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:nil];
            continue;
        }

        if (type == S_IFLNK) {
            const char *target = archive_entry_symlink(entry);
            [fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent
                withIntermediateDirectories:YES attributes:nil error:nil];
            [fm removeItemAtPath:dest error:nil];
            if (target) {
                [fm createSymbolicLinkAtPath:dest
                         withDestinationPath:[NSString stringWithUTF8String:target]
                                       error:nil];
            }
            archive_read_data_skip(a);
            continue;
        }

        [fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent
            withIntermediateDirectories:YES attributes:nil error:nil];
        [fm removeItemAtPath:dest error:nil];

        int fd = open(dest.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0) {
            pendingError = IRErr([NSString stringWithFormat:@"create %@", safe]);
            ok = NO;
            break;
        }

        ssize_t n;
        while ((n = archive_read_data(a, buf, 65536)) > 0) {
            ssize_t off = 0;
            while (off < n) {
                ssize_t w = write(fd, buf + off, (size_t)(n - off));
                if (w <= 0) {
                    if (errno == EINTR) continue;
                    pendingError = IRErr([NSString stringWithFormat:@"write %@", safe]);
                    ok = NO;
                    break;
                }
                off += w;
            }
            if (!ok) break;
        }
        mode_t perm = archive_entry_perm(entry);
        if (perm) fchmod(fd, perm);
        close(fd);
      }
    }
    free(buf);
    if (!ok && error && pendingError) *error = pendingError;

    archive_read_close(a);
    archive_read_free(a);
    return ok;
}

/* Iterative depth-first walk with an explicit heap stack. The previous
 * recursive version carried a 64KB stack buffer per level, so a deeply
 * nested app bundle (frameworks inside frameworks) overflowed the
 * ~512KB GCD worker stack during helper creation. */
+ (BOOL)addDirectory:(NSString *)root
           relative:(NSString *)relative
            archive:(struct archive *)a
              error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    char *buf = malloc(65536);
    if (!buf) {
        if (error) *error = IRErr(@"out of memory");
        return NO;
    }

    /* Relative paths still to visit; children pushed in reverse so the
     * walk stays depth-first, directory entries before their contents. */
    NSMutableArray<NSString *> *stack = [NSMutableArray array];
    {
        NSString *dir = relative.length ? [root stringByAppendingPathComponent:relative] : root;
        NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:error];
        if (!names) { free(buf); return NO; }
        for (NSString *name in names.reverseObjectEnumerator) {
            [stack addObject:relative.length
                ? [relative stringByAppendingPathComponent:name] : name];
        }
    }

    BOOL ok = YES;
    NSError *pendingError = nil;
    while (ok && stack.count) {
      @autoreleasepool {
        NSString *rel = stack.lastObject;
        [stack removeLastObject];
        NSString *full = [root stringByAppendingPathComponent:rel];
        /* lstat, not attributesOfItemAtPath: the latter follows symlinks, so a
         * framework link would be archived as a duplicate directory tree and
         * an executable's +x bit would be lost with the hardcoded mode. */
        struct stat st;
        if (lstat(full.fileSystemRepresentation, &st) != 0) continue;

        if (S_ISLNK(st.st_mode)) {
            struct archive_entry *e = archive_entry_new();
            archive_entry_set_pathname(e, rel.fileSystemRepresentation);
            archive_entry_set_filetype(e, S_IFLNK);
            archive_entry_set_perm(e, 0755);
            NSString *target = [fm destinationOfSymbolicLinkAtPath:full error:nil];
            if (target) archive_entry_set_symlink(e, target.fileSystemRepresentation);
            archive_write_header(a, e);
            archive_entry_free(e);
            continue;
        }

        if (S_ISDIR(st.st_mode)) {
            struct archive_entry *e = archive_entry_new();
            archive_entry_set_pathname(e, rel.fileSystemRepresentation);
            archive_entry_set_filetype(e, S_IFDIR);
            archive_entry_set_perm(e, 0755);
            archive_entry_set_size(e, 0);
            archive_write_header(a, e);
            archive_entry_free(e);
            NSError *listError = nil;
            NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:full error:&listError];
            if (!names) { pendingError = listError; ok = NO; break; }
            for (NSString *name in names.reverseObjectEnumerator) {
                [stack addObject:[rel stringByAppendingPathComponent:name]];
            }
            continue;
        }

        if (!S_ISREG(st.st_mode)) continue;

        unsigned long long size = (unsigned long long)st.st_size;
        mode_t perm = (mode_t)(st.st_mode & 0777);
        if (perm == 0) perm = 0644;
        struct archive_entry *e = archive_entry_new();
        archive_entry_set_pathname(e, rel.fileSystemRepresentation);
        archive_entry_set_filetype(e, S_IFREG);
        archive_entry_set_perm(e, perm);
        archive_entry_set_size(e, (int64_t)size);
        int headerResult = archive_write_header(a, e);
        archive_entry_free(e);
        if (headerResult != IR_ARCHIVE_OK) {
            pendingError = IRErr([NSString stringWithFormat:@"header %@", rel]);
            ok = NO;
            break;
        }

        int fd = open(full.fileSystemRepresentation, O_RDONLY);
        if (fd < 0) {
            pendingError = IRErr([NSString stringWithFormat:@"open %@", rel]);
            ok = NO;
            break;
        }
        ssize_t n;
        while ((n = read(fd, buf, 65536)) > 0) {
            ssize_t off = 0;
            while (off < n) {
                ssize_t w = archive_write_data(a, buf + off, (size_t)(n - off));
                if (w <= 0) { ok = NO; break; }
                off += w;
            }
            if (!ok) break;
        }
        close(fd);
        if (!ok && !pendingError) {
            pendingError = IRErr([NSString stringWithFormat:@"write %@", rel]);
        }
      }
    }
    free(buf);
    if (!ok && error && pendingError) *error = pendingError;
    return ok;
}

+ (BOOL)createZipFromDirectory:(NSString *)directory
                        atPath:(NSString *)zipPath
                         error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm removeItemAtPath:zipPath error:nil];
    [fm createDirectoryAtPath:zipPath.stringByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:nil];

    struct archive *a = archive_write_new();
    if (!a) {
        if (error) *error = IRErr(@"archive_write_new failed");
        return NO;
    }
    archive_write_set_format_zip(a);
    archive_write_set_options(a, "zip:compression=deflate");
    if (archive_write_open_filename(a, zipPath.fileSystemRepresentation) != IR_ARCHIVE_OK) {
        if (error) *error = IRErr(@"cannot create archive");
        archive_write_free(a);
        return NO;
    }

    BOOL ok = [self addDirectory:directory relative:@"" archive:a error:error];
    archive_write_close(a);
    archive_write_free(a);
    if (!ok) [fm removeItemAtPath:zipPath error:nil];
    return ok;
}

@end

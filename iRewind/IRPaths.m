#import "IRPaths.h"

@implementation IRPaths

+ (void)prepare {
    NSFileManager *fm = NSFileManager.defaultManager;
    /* Only the folders this mode actually uses: the main app never writes
     * decrypted IPAs (the helper does, in its own container), and the
     * helper never downloads or builds helpers. Creating all four in both
     * modes left a permanently empty Documents/Decrypted in the main app
     * (and empty Downloads/Helpers in the helper). */
    NSArray<NSString *> *needed = [self isHelperMode]
        ? @[[self decrypted], [self work]]
        : @[[self downloads], [self helpers], [self work]];
    for (NSString *p in needed) {
        [fm createDirectoryAtPath:p withIntermediateDirectories:YES attributes:nil error:nil];
    }
    /* Clean up the unused folders earlier versions created, but only when
     * empty — never delete anything the user put there. */
    NSArray<NSString *> *unused = [self isHelperMode]
        ? @[[self downloads], [self helpers]]
        : @[[self decrypted]];
    for (NSString *p in unused) {
        if ([fm contentsOfDirectoryAtPath:p error:nil].count == 0) {
            [fm removeItemAtPath:p error:nil];
        }
    }
}

+ (NSString *)documents {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

+ (NSString *)downloads {
    return [[self documents] stringByAppendingPathComponent:@"Downloads"];
}

+ (NSString *)decrypted {
    return [[self documents] stringByAppendingPathComponent:@"Decrypted"];
}

+ (NSString *)helpers {
    return [[self documents] stringByAppendingPathComponent:@"Helpers"];
}

+ (NSString *)work {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    return [caches stringByAppendingPathComponent:@"irewind/work"];
}

+ (NSString *)embeddedTargetRoot {
    return [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"EmbeddedTarget"];
}

+ (BOOL)isHelperMode {
    id flag = [NSBundle.mainBundle objectForInfoDictionaryKey:@"IRHelperMode"];
    return [flag boolValue];
}

@end

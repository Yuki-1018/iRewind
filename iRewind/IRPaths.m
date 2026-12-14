#import "IRPaths.h"

@implementation IRPaths

+ (void)prepare {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *p in @[[self downloads], [self decrypted], [self helpers], [self work]]) {
        [fm createDirectoryAtPath:p withIntermediateDirectories:YES attributes:nil error:nil];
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

#import "IRLog.h"
#import "IRPaths.h"

static NSLock *gLock;
static NSMutableArray<NSString *> *gLines;
static NSString *gLogPath;

@implementation IRLog

+ (void)initialize {
    if (self != IRLog.class) return;
    gLock = [NSLock new];
    gLines = [NSMutableArray array];
}

+ (NSString *)logPath {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLogPath = [[IRPaths documents] stringByAppendingPathComponent:@"irewind.log"];
    });
    return gLogPath;
}

+ (void)append:(NSString *)format, ... {
    va_list ap;
    va_start(ap, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);

    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"%@ %@", [df stringFromDate:NSDate.date], body];

    [gLock lock];
    [gLines addObject:line];
    if (gLines.count > 4000) [gLines removeObjectsInRange:NSMakeRange(0, 1000)];
    NSString *path = [self logPath];
    [gLock unlock];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [IRPaths prepare];
        NSData *data = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
        if (!data) return;
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            [data writeToFile:path atomically:NO];
            return;
        }
        @try {
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        } @catch (__unused NSException *e) {
        }
    });
}

+ (NSArray<NSString *> *)tail:(NSUInteger)lines {
    [gLock lock];
    NSUInteger start = gLines.count > lines ? gLines.count - lines : 0;
    NSArray *copy = [gLines subarrayWithRange:NSMakeRange(start, gLines.count - start)];
    [gLock unlock];
    return copy;
}

+ (void)clear {
    [gLock lock];
    [gLines removeAllObjects];
    NSString *path = [self logPath];
    [gLock unlock];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

@end

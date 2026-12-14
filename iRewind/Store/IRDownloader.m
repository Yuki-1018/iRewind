#import "IRDownloader.h"

@interface IRDownloader () <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, copy) NSString *destination;
@property (nonatomic, copy) void (^progressBlock)(int64_t, int64_t);
@property (nonatomic, copy) void (^completionBlock)(NSError *);
@property (nonatomic, strong) NSURLSessionDownloadTask *task;
@property (nonatomic) BOOL finished;
@end

static NSMutableSet<IRDownloader *> *gActive;

@implementation IRDownloader

+ (instancetype)downloadURL:(NSURL *)url
                     toPath:(NSString *)path
                   progress:(void (^)(int64_t, int64_t))progress
                 completion:(void (^)(NSError *))completion {
    IRDownloader *d = [IRDownloader new];
    d.destination = path;
    d.progressBlock = progress;
    d.completionBlock = completion;

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    cfg.timeoutIntervalForRequest = 120;
    cfg.timeoutIntervalForResource = 3600;
    d.session = [NSURLSession sessionWithConfiguration:cfg delegate:d delegateQueue:nil];

    @synchronized (gActive ?: (gActive = [NSMutableSet set])) {
        [gActive addObject:d];
    }

    d.task = [d.session downloadTaskWithURL:url];
    [d.task resume];
    return d;
}

- (void)cancel {
    [self.task cancel];
}

- (void)finish:(NSError *)error {
    @synchronized (self) {
        if (self.finished) return;
        self.finished = YES;
    }
    [self.session finishTasksAndInvalidate];
    @synchronized (gActive) {
        [gActive removeObject:self];
    }
    void (^done)(NSError *) = self.completionBlock;
    self.completionBlock = nil;
    if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(error); });
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    void (^p)(int64_t, int64_t) = self.progressBlock;
    if (p) p(totalBytesWritten, totalBytesExpectedToWrite);
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *error = nil;
    [fm removeItemAtPath:self.destination error:nil];
    [fm createDirectoryAtPath:self.destination.stringByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:nil];
    if (![fm moveItemAtURL:location toURL:[NSURL fileURLWithPath:self.destination] error:&error]) {
        [self finish:error];
        return;
    }
    [self finish:nil];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    if (error && !self.finished) {
        [self finish:error];
    }
}

@end

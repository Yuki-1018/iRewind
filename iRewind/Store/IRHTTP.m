#import "IRHTTP.h"

@implementation IRHTTPResult
@end

@implementation IRHTTP

+ (NSURLSession *)session {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 60;
        cfg.timeoutIntervalForResource = 3600;
        cfg.HTTPShouldSetCookies = YES;
        cfg.HTTPCookieStorage = [NSHTTPCookieStorage sharedHTTPCookieStorage];
        cfg.HTTPAdditionalHeaders = @{
            @"Accept-Language": @"en-US,en;q=0.9",
        };
        session = [NSURLSession sessionWithConfiguration:cfg];
    });
    return session;
}

+ (void)send:(NSURLRequest *)request
  completion:(void (^)(IRHTTPResult *, NSError *))completion {
    NSURLSessionDataTask *task = [[self session] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error) {
                completion(nil, error);
                return;
            }
            IRHTTPResult *r = [IRHTTPResult new];
            if ([response isKindOfClass:NSHTTPURLResponse.class]) {
                NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
                r.status = http.statusCode;
                NSMutableDictionary *h = [NSMutableDictionary dictionary];
                [http.allHeaderFields enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
                    h[[k description]] = [v description];
                }];
                r.headers = h;
            }
            r.body = data ?: [NSData data];
            completion(r, nil);
        }];
    [task resume];
}

+ (IRHTTPResult *)sendSync:(NSURLRequest *)request error:(NSError **)error {
    NSCAssert(!NSThread.isMainThread, @"sendSync on the main thread would deadlock the UI");
    __block IRHTTPResult *result = nil;
    __block NSError *err = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [self send:request completion:^(IRHTTPResult *r, NSError *e) {
        result = r;
        err = e;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (error) *error = err;
    return result;
}

+ (id)propertyList:(NSData *)data error:(NSError **)error {
    if (!data.length) {
        if (error) *error = [NSError errorWithDomain:@"com.yuki1018.irewind.http" code:1
                                            userInfo:@{NSLocalizedDescriptionKey: @"empty response"}];
        return nil;
    }
    NSError *err = nil;
    id plist = [NSPropertyListSerialization propertyListWithData:data
                                                         options:NSPropertyListImmutable
                                                          format:NULL
                                                           error:&err];
    if (!plist && error) *error = err;
    return plist;
}

+ (id)json:(NSData *)data error:(NSError **)error {
    if (!data.length) {
        if (error) *error = [NSError errorWithDomain:@"com.yuki1018.irewind.http" code:1
                                            userInfo:@{NSLocalizedDescriptionKey: @"empty response"}];
        return nil;
    }
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
}

@end

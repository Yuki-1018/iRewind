#import "IRManifestServer.h"

#include <stdlib.h>
#import "IRLog.h"

#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <unistd.h>

static NSString *const IRManifestPath = @"/manifest.plist";
static NSString *const IRPackagePath = @"/package.ipa";

@implementation IRManifestServer
{
    int _listenFD;
    uint16_t _port;
    dispatch_queue_t _queue;
    dispatch_source_t _source;
    BOOL _running;
    NSString *_ipaPath;
    NSString *_bundleID;
    NSString *_title;
    NSString *_version;
    void (^_onPackageServed)(void);
}

- (instancetype)initWithIPAPath:(NSString *)ipaPath
                      bundleID:(NSString *)bundleID
                         title:(NSString *)title
                       version:(NSString *)version {
    self = [super init];
    if (self) {
        _ipaPath = ipaPath.copy;
        _bundleID = bundleID.copy;
        _title = title.copy;
        _version = version.copy;
        _listenFD = -1;
        _running = NO;
        _queue = dispatch_queue_create("com.yuki1018.irewind.manifestserver", DISPATCH_QUEUE_CONCURRENT);
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (nullable instancetype)start:(NSError **)error {
    @synchronized (self) {
        if (_running) return self;
    }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno
                    userInfo:@{NSLocalizedDescriptionKey: @"cannot create socket"}];
        return nil;
    }

    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof addr);
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(0); /* ephemeral */

    if (bind(fd, (struct sockaddr *)&addr, sizeof addr) < 0) {
        close(fd);
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno
                    userInfo:@{NSLocalizedDescriptionKey: @"cannot bind loopback"}];
        return nil;
    }

    if (listen(fd, 16) < 0) {
        close(fd);
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno
                    userInfo:@{NSLocalizedDescriptionKey: @"listen failed"}];
        return nil;
    }

    socklen_t len = sizeof addr;
    if (getsockname(fd, (struct sockaddr *)&addr, &len) < 0) {
        close(fd);
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno
                    userInfo:@{NSLocalizedDescriptionKey: @"getsockname failed"}];
        return nil;
    }
    _port = ntohs(addr.sin_port);

    _listenFD = fd;
    _running = YES;
    _source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, _queue);
    dispatch_source_set_event_handler(_source, ^{
        [self acceptLoop];
    });
    dispatch_source_set_cancel_handler(_source, ^{
        if (_listenFD >= 0) close(_listenFD);
        _listenFD = -1;
    });
    dispatch_resume(_source);
    return self;
}

- (void)stop {
    @synchronized (self) {
        if (!_running) return;
        _running = NO;
    }
    if (_source) dispatch_source_cancel(_source);
}

- (NSString *)manifestURLString {
    if (!_port) return nil;
    return [NSString stringWithFormat:@"http://127.0.0.1:%hu%@", _port, IRManifestPath];
}

- (NSString *)packageURLString {
    if (!_port) return nil;
    return [NSString stringWithFormat:@"http://127.0.0.1:%hu%@", _port, IRPackagePath];
}

- (void)acceptLoop {
    /* Level-triggered dispatch source: one accept per event is enough. */
    if (!_running || _listenFD < 0) return;
    int client = accept(_listenFD, NULL, NULL);
    if (client < 0) return;
    dispatch_async(_queue, ^{
        [self handleClient:client];
    });
}

static NSString *IRXMLEscape(NSString *s) {
    if (!s) return @"";
    NSMutableString *out = [NSMutableString stringWithString:s];
    [out replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, out.length)];
    return out;
}

- (void)handleClient:(int)client {
    char buf[16384];
    ssize_t n = read(client, buf, sizeof buf - 1);
    if (n <= 0) { close(client); return; }
    buf[n] = '\0';

    NSString *method = nil;
    NSString *path = nil;
    NSString *request = [NSString stringWithCString:buf encoding:NSASCIIStringEncoding] ?: @"";
    NSArray<NSString *> *parts = [request componentsSeparatedByString:@"\r\n"];
    if (parts.count > 0) {
        NSArray<NSString *> *first = [parts[0] componentsSeparatedByString:@" "];
        if (first.count >= 2) { method = first[0]; path = first[1]; }
    }

    BOOL isHead = [method isEqualToString:@"HEAD"];
    /* Every system-installer fetch lands here; logging it is what tells
     * a rejected OTA (no fetch at all) apart from a failed download. */
    IRLogf(@"manifest-server: %@ %@", method ?: @"?", path ?: @"?");
    if ([path isEqualToString:IRManifestPath]) {
        [self serveManifest:client isHead:isHead];
    } else if ([path isEqualToString:IRPackagePath]) {
        [self servePackage:client isHead:isHead request:request];
    } else {
        [self sendResponse:client status:404 body:[@"not found" dataUsingEncoding:NSUTF8StringEncoding]
                  mimeType:@"text/plain" isHead:isHead];
    }
    close(client);
}

- (void)serveManifest:(int)client isHead:(BOOL)isHead {
    /* OTA manifest grammar: items -> { assets[], metadata{} }. */
    NSMutableString *xml = [NSMutableString string];
    [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
    [xml appendString:@"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"];
    [xml appendString:@"<plist version=\"1.0\">\n"];
    [xml appendString:@"<dict>\n\t<key>items</key>\n\t<array>\n\t\t<dict>\n"];
    [xml appendString:@"\t\t\t<key>assets</key>\n\t\t\t<array>\n\t\t\t\t<dict>\n"];
    [xml appendString:@"\t\t\t\t\t<key>kind</key>\n\t\t\t\t\t<string>software-package</string>\n"];
    [xml appendFormat:@"\t\t\t\t\t<key>url</key>\n\t\t\t\t\t<string>%@</string>\n", IRXMLEscape(self.packageURLString)];
    [xml appendString:@"\t\t\t\t</dict>\n\t\t\t</array>\n"];
    [xml appendString:@"\t\t\t<key>metadata</key>\n\t\t\t<dict>\n"];
    [xml appendFormat:@"\t\t\t\t<key>bundle-identifier</key>\n\t\t\t\t<string>%@</string>\n", IRXMLEscape(_bundleID)];
    [xml appendFormat:@"\t\t\t\t<key>bundle-version</key>\n\t\t\t\t<string>%@</string>\n", IRXMLEscape(_version)];
    [xml appendString:@"\t\t\t\t<key>kind</key>\n\t\t\t\t<string>software</string>\n"];
    [xml appendFormat:@"\t\t\t\t<key>title</key>\n\t\t\t\t<string>%@</string>\n", IRXMLEscape(_title)];
    [xml appendString:@"\t\t\t</dict>\n\t\t</dict>\n\t</array>\n</dict>\n"];
    [xml appendString:@"</plist>\n"];

    NSData *data = [xml dataUsingEncoding:NSUTF8StringEncoding];
    [self sendResponse:client status:200 body:data mimeType:@"text/xml; charset=utf-8" isHead:isHead];
}

static BOOL IRSendAll(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = send(fd, p, len, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return NO;
        }
        p += n;
        len -= (size_t)n;
    }
    return YES;
}

- (void)servePackage:(int)client isHead:(BOOL)isHead request:(NSString *)request {
    /* Stream the IPA instead of loading it whole: App Store IPAs routinely
     * exceed available RAM-friendly sizes (hundreds of MB to multiple GB).
     * Single-range requests are honored (system installers may resume or
     * probe with Range), as are HEAD probes. */
    int fd = open(_ipaPath.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) {
        [self sendResponse:client status:404 body:[@"ipa missing" dataUsingEncoding:NSUTF8StringEncoding]
                 mimeType:@"text/plain" isHead:isHead];
        return;
    }
    struct stat st;
    if (fstat(fd, &st) != 0) {
        close(fd);
        [self sendResponse:client status:500 body:[@"stat failed" dataUsingEncoding:NSUTF8StringEncoding]
                 mimeType:@"text/plain" isHead:isHead];
        return;
    }

    int64_t size = (int64_t)st.st_size;
    int64_t start = 0;
    int64_t end = size - 1;
    BOOL partial = NO;
    for (NSString *line in [request componentsSeparatedByString:@"\r\n"]) {
        if (line.length < 6 || [[line substringToIndex:6] caseInsensitiveCompare:@"Range:"] != NSOrderedSame) {
            continue;
        }
        NSString *spec = [[line substringFromIndex:6]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (![spec hasPrefix:@"bytes="]) continue;
        spec = [spec substringFromIndex:6];
        NSArray<NSString *> *rangeParts = [spec componentsSeparatedByString:@"-"];
        if (rangeParts.count != 2) continue;
        NSString *from = rangeParts[0];
        NSString *to = rangeParts[1];
        if (from.length == 0 && to.length > 0) {
            int64_t suffix = [to longLongValue];
            start = size > suffix ? size - suffix : 0;
            end = size - 1;
        } else {
            start = [from longLongValue];
            end = to.length ? [to longLongValue] : size - 1;
        }
        partial = YES;
        break;
    }
    if (end >= size) end = size - 1;
    if (start < 0) start = 0;
    if (partial && (size == 0 || start >= size || end < start)) {
        NSString *head = [NSString stringWithFormat:
            @"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */%lld\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            (long long)size];
        NSData *headData = [head dataUsingEncoding:NSASCIIStringEncoding];
        IRSendAll(client, headData.bytes, headData.length);
        close(fd);
        return;
    }

    int64_t length = size > 0 ? (end - start + 1) : 0;
    NSMutableString *head = [NSMutableString stringWithFormat:
        @"HTTP/1.1 %ld %@\r\nContent-Length: %lld\r\n",
        (long)(partial ? 206 : 200), partial ? @"Partial Content" : @"OK", (long long)length];
    if (partial) {
        [head appendFormat:@"Content-Range: bytes %lld-%lld/%lld\r\n",
            (long long)start, (long long)end, (long long)size];
    }
    [head appendString:@"Content-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"];
    NSData *headData = [head dataUsingEncoding:NSASCIIStringEncoding];
    if (!IRSendAll(client, headData.bytes, headData.length)) { close(fd); return; }
    if (isHead) { close(fd); return; }

    if (start > 0 && lseek(fd, (off_t)start, SEEK_SET) < 0) { close(fd); return; }
    char *buf = malloc(131072);
    if (!buf) { close(fd); return; }
    int64_t remaining = length;
    BOOL complete = YES;
    while (remaining > 0) {
        size_t want = remaining > 131072 ? 131072 : (size_t)remaining;
        ssize_t n = read(fd, buf, want);
        if (n <= 0) { complete = NO; break; }
        if (!IRSendAll(client, buf, (size_t)n)) { complete = NO; break; }
        remaining -= n;
    }
    free(buf);
    close(fd);
    IRLogf(@"manifest-server: served package %lld bytes (start=%lld partial=%d complete=%d)",
           (long long)(length - remaining), (long long)start, partial, complete);
    if (complete && !partial) {
        void (^served)(void) = _onPackageServed;
        if (served) served();
    }
}

- (void)sendResponse:(int)client status:(NSInteger)status body:(NSData *)body mimeType:(NSString *)mimeType isHead:(BOOL)isHead {
    NSMutableString *head = [NSMutableString string];
    [head appendFormat:@"HTTP/1.1 %ld %@\r\n", (long)status,
                         status == 200 ? @"OK" : status == 404 ? @"Not Found" : @"Internal Server Error"];
    [head appendFormat:@"Content-Length: %lu\r\n", (unsigned long)body.length];
    [head appendFormat:@"Content-Type: %@\r\n", mimeType];
    [head appendString:@"Connection: close\r\n\r\n"];

    NSMutableData *out = [NSMutableData dataWithData:[head dataUsingEncoding:NSASCIIStringEncoding]];
    if (!isHead) [out appendData:body];
    IRSendAll(client, out.bytes, out.length);
}

@end

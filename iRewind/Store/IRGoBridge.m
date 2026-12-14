#import "IRGoBridge.h"
#import "IRDevice.h"
#import "IRLog.h"

#import <Security/Security.h>
#import <UIKit/UIKit.h>
#import <stdlib.h>
#import <sys/stat.h>
#import <errno.h>
#import <stdio.h>
#import <unistd.h>

/* PancakeStore-LE ipatool bridge C API (GoBridge/libPancakeIPATool.a).
 * weak_import so the app still links/runs in fallback mode when the Go
 * archives were not built (make go-bridge). */
extern char *PancakeIPAToolLogin(char *raw) __attribute__((weak_import));
extern char *PancakeIPAToolListVersions(char *raw) __attribute__((weak_import));
extern char *PancakeIPAToolResolveVersions(char *raw) __attribute__((weak_import));
extern char *PancakeIPAToolDownload(char *raw) __attribute__((weak_import));
extern void PancakeIPAToolFree(char *value) __attribute__((weak_import));

static NSString *const IRStateService = @"com.yuki1018.irewind.gostate";
static NSString *const IRStateAccount = @"state";
static NSString *const IRDeviceIDKey = @"IRGoDeviceIdentifier";
static NSString *const IRErrorDomain = @"com.yuki1018.irewind.go";
/* Matches IRAuthErrorNeedsAuthCode so callers can map uniformly. */
static const NSInteger IRGoErrorAuthCodeRequired = 100;

static id IRGoLock(void) {
    static id lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

static NSError *IRGoError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:IRErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"go bridge error"}];
}

/* --- persisted bridge state (one Keychain item holding a JSON blob) --- */

static NSMutableDictionary *IRDefaultState(void) {
    return [@{@"v": @1,
              @"keychain": @{},
              @"cookies": @[],
              @"hardwareID": @"",
              @"account": @{}} mutableCopy];
}

static NSMutableDictionary *IRLoadState(void) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: IRStateService,
        (__bridge id)kSecAttrAccount: IRStateAccount,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (st != errSecSuccess || !result) return IRDefaultState();
    NSData *data = (__bridge_transfer NSData *)result;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![parsed isKindOfClass:NSDictionary.class]) return IRDefaultState();
    NSMutableDictionary *state = [parsed mutableCopy];
    if (![state[@"keychain"] isKindOfClass:NSDictionary.class]) state[@"keychain"] = @{};
    if (![state[@"cookies"] isKindOfClass:NSArray.class]) state[@"cookies"] = @[];
    if (![state[@"hardwareID"] isKindOfClass:NSString.class]) state[@"hardwareID"] = @"";
    if (![state[@"account"] isKindOfClass:NSDictionary.class]) state[@"account"] = @{};
    return state;
}

static void IRSaveState(NSDictionary *state) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
    if (!data) return;
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: IRStateService,
        (__bridge id)kSecAttrAccount: IRStateAccount,
    };
    NSMutableDictionary *add = [query mutableCopy];
    add[(__bridge id)kSecValueData] = data;
    add[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly;
    OSStatus st = SecItemAdd((__bridge CFDictionaryRef)add, NULL);
    if (st == errSecDuplicateItem) {
        NSDictionary *update = @{
            (__bridge id)kSecValueData: data,
            (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        };
        SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)update);
    }
}

static NSString *IRDeviceIdentifier(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *existing = [defaults stringForKey:IRDeviceIDKey];
    if (existing.length) return existing;
    NSString *value = UIDevice.currentDevice.identifierForVendor.UUIDString
        ?: NSUUID.UUID.UUIDString;
    [defaults setObject:value forKey:IRDeviceIDKey];
    [defaults synchronize];
    return value;
}

static NSString *IRLastGoLine;

/* Dedicated lock for the last-line slot ONLY. It must never be IRGoLock():
 * the *Sync cores below hold IRGoLock for the entire (multi-minute) Go
 * call, while lastOutputLine is read from the main thread during cell
 * rendering (Settings sign-in stage label) and written by the stdout
 * drain thread. Sharing that lock froze the main thread in
 * objc_sync_enter during sign-in until the Watchdog (0x8BADF00D) killed
 * the app, and stalled the drain thread (pipe fills -> Go blocks on
 * stdout). This lock is only ever held for a pointer swap. */
static id IRGoLineLock(void) {
    static id lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

/* Unicorn engine spin-up chatter repeats ~8 lines for every signed store
 * request (dozens per display-version resolve) and drowns the stage logs
 * that actually diagnose stalls. Drop those exact boilerplate lines;
 * anything mentioning failure/error is always kept. */
static BOOL IRGoLogLineIsBoilerplate(NSString *line) {
    NSString *lower = line.lowercaseString;
    if ([lower containsString:@"fail"] || [lower containsString:@"error"]) return NO;
    for (NSString *needle in @[
            @"[unicorn] native api bindings registered",
            @"[unicorn] linked api version",
            @"[unicorn] execution backend",
            @"[unicorn] checking arm64",
            @"[unicorn] opening arm64 engine",
            @"[unicorn] selecting arm64 cpu model",
            @"[unicorn] configuring translation engine",
            @"[unicorn] initializing tci",
            @"[unicorn] arm64 engine initialized",
            @"[unicorn] arm64 engine opened",
        ]) {
        if ([lower containsString:needle]) return YES;
    }
    return NO;
}

static void IRSetLastGoLine(NSString *line) {
    @synchronized (IRGoLineLock()) {
        IRLastGoLine = line;
    }
}

/* Cached hasSession result, warmed off the main thread at launch and
 * refreshed from in-memory state after every bridge call (never read back
 * from the Keychain on the main thread during cell rendering). */
static BOOL IRHasSessionCached;
static BOOL IRHasSessionKnown;

/* Login singleflight: sign-in cancel is UI-side only and the Go call
 * keeps running under IRGoLock, so concurrent calls with the same
 * email + code-presence share one flight instead of queueing a second
 * full login behind the first. */
static NSCondition *IRLoginFlightCondition(void) {
    static NSCondition *cond;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cond = [NSCondition new]; });
    return cond;
}
static NSString *IRLoginFlightKey;
static IRAccount *IRLoginFlightAccount;
static NSError *IRLoginFlightError;
static BOOL IRLoginFlightRunning;
static NSUInteger IRLoginFlightGeneration;
static NSUInteger IRLoginFlightResultGeneration;

static void IRUpdateHasSessionCache(NSDictionary *state) {
    NSDictionary *account = [state[@"account"] isKindOfClass:NSDictionary.class] ? state[@"account"] : @{};
    BOOL value = [account[@"directoryServicesIdentifier"] length]
        && [account[@"passwordToken"] length];
    @synchronized (IRGoLineLock()) {
        IRHasSessionCached = value;
        IRHasSessionKnown = YES;
    }
}

@implementation IRGoBridge

+ (void)startCapturingOutput {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        /* Unbuffered C stdout, then fd 1 -> pipe (same setup as
         * PancakeStore-LE's MuffinStoreJailedApp init). Go's fmt goes
         * straight to fd 1; the drain queue is the only reader, so the
         * pipe can never fill up and block the engine. */
        setvbuf(stdout, NULL, _IONBF, 0);
        int fds[2];
        if (pipe(fds) != 0) {
            IRLogf(@"go-bridge: stdout pipe failed (errno %d)", errno);
            return;
        }
        dup2(fds[1], STDOUT_FILENO);
        close(fds[1]);
        int readFd = fds[0];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            FILE *in = fdopen(readFd, "r");
            if (!in) return;
            char *line = NULL;
            size_t cap = 0;
            ssize_t len;
            while ((len = getline(&line, &cap, in)) > 0) {
                while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) {
                    line[--len] = '\0';
                }
                if (len == 0) continue;
                NSString *text = [[NSString alloc] initWithUTF8String:line];
                if (!text) continue;
                if (IRGoLogLineIsBoilerplate(text)) continue;
                IRSetLastGoLine(text);
                IRLogf(@"go: %@", text);
            }
            free(line);
        });
        IRLogf(@"go-bridge: stdout capture started");
        /* Warm the hasSession cache off the main thread so later
         * main-thread readers (cell rendering) never touch the Keychain. */
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            (void)[IRGoBridge hasSession];
        });
    });
}

+ (NSString *)lastOutputLine {
    /* Main-thread safe: brief dedicated lock (see IRGoLineLock). */
    @synchronized (IRGoLineLock()) {
        return IRLastGoLine;
    }
}

+ (BOOL)isAvailable {
    return PancakeIPAToolLogin != NULL && PancakeIPAToolListVersions != NULL
        && PancakeIPAToolResolveVersions != NULL && PancakeIPAToolDownload != NULL;
}

+ (BOOL)hasSession {
    if (!self.isAvailable) return NO;
    /* Main-thread safe BY CONSTRUCTION (watchdog 0x8BADF00D fix):
     * - never acquires IRGoLock (held for whole multi-minute Go calls);
     * - never does Keychain IPC while on the main thread (cell rendering
     *   can call this via Store flows). The cache is warmed off-main at
     *   launch (startCapturingOutput) and refreshed after every bridge
     *   call from in-memory state. Before warming completes, a main-thread
     *   caller gets the last known value and a background recompute is
     *   kicked off; background callers compute synchronously once. */
    @synchronized (IRGoLineLock()) {
        if (IRHasSessionKnown) return IRHasSessionCached;
    }
    if (NSThread.isMainThread) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            (void)[IRGoBridge hasSession];
        });
        return NO;
    }
    NSDictionary *state = IRLoadState();
    IRUpdateHasSessionCache(state);
    @synchronized (IRGoLineLock()) {
        return IRHasSessionCached;
    }
}

+ (void)clearSession {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: IRStateService,
        (__bridge id)kSecAttrAccount: IRStateAccount,
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
    [NSUserDefaults.standardUserDefaults removeObjectForKey:IRDeviceIDKey];
    @synchronized (IRGoLineLock()) {
        IRHasSessionCached = NO;
        IRHasSessionKnown = YES;
    }
}

#pragma mark - bridge plumbing

+ (NSDictionary *)call:(char *(*)(char *))fn request:(NSDictionary *)request error:(NSError **)error {
    NSData *json = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
    if (!json) {
        if (error) *error = IRGoError(1, @"request serialization failed");
        return nil;
    }
    NSString *requestText = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    char *raw = fn((char *)requestText.UTF8String);
    if (!raw) {
        if (error) *error = IRGoError(1, @"go bridge returned no response");
        return nil;
    }
    NSString *responseText = [NSString stringWithUTF8String:raw];
    if (PancakeIPAToolFree) PancakeIPAToolFree(raw);
    else free(raw);

    id parsed = [NSJSONSerialization JSONObjectWithData:[responseText dataUsingEncoding:NSUTF8StringEncoding]
                                                options:0 error:nil];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        if (error) *error = IRGoError(1, @"go bridge returned a malformed response");
        return nil;
    }
    return parsed;
}

+ (NSMutableDictionary *)baseRequestWithState:(NSMutableDictionary *)state {
    return [@{
        @"deviceIdentifier": IRDeviceIdentifier(),
        @"hardwareID": state[@"hardwareID"] ?: @"",
        @"homeDirectory": NSHomeDirectory(),
        @"keychain": state[@"keychain"] ?: @{},
        @"cookies": state[@"cookies"] ?: @[],
    } mutableCopy];
}

/* Persist any rotated state the bridge handed back (runs even on failure:
 * anisette/AMD state rotates during provisioning attempts). */
+ (void)saveResponseState:(NSDictionary *)response into:(NSMutableDictionary *)state {
    if ([response[@"keychain"] isKindOfClass:NSDictionary.class]) state[@"keychain"] = response[@"keychain"];
    if ([response[@"cookies"] isKindOfClass:NSArray.class]) state[@"cookies"] = response[@"cookies"];
    if ([response[@"hardwareID"] length]) state[@"hardwareID"] = response[@"hardwareID"];
    IRSaveState(state);
    IRUpdateHasSessionCache(state);
}

/* The *Sync cores hold IRGoLock for the full Go call (seconds to minutes).
 * They must NEVER run on the main thread: a blocking call there freezes
 * UI rendering until the Watchdog (0x8BADF00D) kills the app. All current
 * callers are background; this guard makes a future misuse fail fast
 * instead of hanging instead of silently deadlocking the UI. */
+ (BOOL)refuseOnMainThread:(SEL)selector error:(NSError **)error {
    if (!NSThread.isMainThread) return NO;
    IRLogf(@"go-bridge: %@ refused on main thread (would block UI -> watchdog)", NSStringFromSelector(selector));
    if (error) *error = IRGoError(1, @"go bridge sync call on main thread refused");
    return YES;
}

+ (NSError *)errorFromResponse:(NSDictionary *)response {
    BOOL needsCode = [response[@"authCodeRequired"] boolValue];
    NSString *message = [response[@"error"] length] ? response[@"error"] : @"go bridge error";
    IRLogf(@"go-bridge: %@", message);
    return IRGoError(needsCode ? IRGoErrorAuthCodeRequired : 1, message);
}

#pragma mark - synchronous cores

+ (IRAccount *)loginWithEmail:(NSString *)email
                     password:(NSString *)password
                     authCode:(NSString *)authCode
                        error:(NSError **)error {
    if (!self.isAvailable) {
        if (error) *error = IRGoError(1, @"go bridge not linked");
        return nil;
    }
    if ([self refuseOnMainThread:_cmd error:error]) return nil;
    IRSetLastGoLine(@"[GoBridge] login request received");
    IRLogf(@"go-bridge: entering PancakeIPAToolLogin (authCode=%@)",
           authCode.length ? @"present" : @"none");
    @synchronized (IRGoLock()) {
        NSMutableDictionary *state = IRLoadState();
        NSMutableDictionary *request = [self baseRequestWithState:state];
        request[@"email"] = email ?: @"";
        request[@"password"] = password ?: @"";
        request[@"authCode"] = authCode ?: @"";

        NSDictionary *response = [self call:PancakeIPAToolLogin request:request error:error];
        IRLogf(@"go-bridge: PancakeIPAToolLogin returned (success=%@ authCodeRequired=%@)",
               response[@"success"] ?: @"?", response[@"authCodeRequired"] ?: @"?");
        if (!response) return nil;
        [self saveResponseState:response into:state];

        if (![response[@"success"] boolValue]) {
            if (error) *error = [self errorFromResponse:response];
            return nil;
        }
        NSDictionary *acct = [response[@"account"] isKindOfClass:NSDictionary.class] ? response[@"account"] : @{};
        NSMutableDictionary *stored = [acct mutableCopy];
        [stored removeObjectForKey:@"password"];
        state[@"account"] = stored;
        IRSaveState(state);
        IRUpdateHasSessionCache(state);

        IRAccount *account = [IRAccount new];
        account.email = acct[@"email"] ?: email ?: @"";
        account.dsid = acct[@"directoryServicesIdentifier"] ?: @"";
        account.passwordToken = acct[@"passwordToken"] ?: @"";
        account.storeFront = [IRDevice normalizedStoreFront:acct[@"storeFront"] ?: @""];
        return account;
    }
}

+ (NSArray<NSString *> *)listVersionsSyncForAppID:(int64_t)appID error:(NSError **)error {
    if (!self.isAvailable) {
        if (error) *error = IRGoError(1, @"go bridge not linked");
        return nil;
    }
    if ([self refuseOnMainThread:_cmd error:error]) return nil;
    @synchronized (IRGoLock()) {
        NSMutableDictionary *state = IRLoadState();
        NSMutableDictionary *request = [self baseRequestWithState:state];
        request[@"appId"] = [@(appID) stringValue];

        NSDictionary *response = [self call:PancakeIPAToolListVersions request:request error:error];
        if (!response) return nil;
        [self saveResponseState:response into:state];
        if (![response[@"success"] boolValue]) {
            if (error && !*error) *error = [self errorFromResponse:response];
            return nil;
        }
        NSArray *ids = response[@"externalVersionIdentifiers"];
        if (![ids isKindOfClass:NSArray.class]) return @[];
        NSMutableArray<NSString *> *out = [NSMutableArray array];
        for (id value in ids) {
            if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class]) {
                [out addObject:[value description]];
            }
        }
        return out;
    }
}

+ (NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *)resolveVersionsSyncForAppID:(int64_t)appID
                                                                                            externalIDs:(NSArray<NSString *> *)externalIDs
                                                                                                    error:(NSError **)error {
    if (!self.isAvailable) {
        if (error) *error = IRGoError(1, @"go bridge not linked");
        return nil;
    }
    if ([self refuseOnMainThread:_cmd error:error]) return nil;
    @synchronized (IRGoLock()) {
        NSMutableDictionary *state = IRLoadState();
        NSMutableDictionary *request = [self baseRequestWithState:state];
        request[@"appId"] = [@(appID) stringValue];
        request[@"versionIds"] = externalIDs.count ? externalIDs : @[];

        NSDictionary *response = [self call:PancakeIPAToolResolveVersions request:request error:error];
        if (!response) return nil;
        [self saveResponseState:response into:state];
        if (![response[@"success"] boolValue]) {
            if (error && !*error) *error = [self errorFromResponse:response];
            return nil;
        }
        NSDictionary *versions = response[@"versions"];
        return [versions isKindOfClass:NSDictionary.class] ? versions : @{};
    }
}

+ (NSString *)downloadSyncForAppID:(int64_t)appID
                 externalVersionID:(NSString *)externalVersionID
                        outputPath:(NSString *)outputPath
                             error:(NSError **)error {
    if (!self.isAvailable) {
        if (error) *error = IRGoError(1, @"go bridge not linked");
        return nil;
    }
    if ([self refuseOnMainThread:_cmd error:error]) return nil;
    @synchronized (IRGoLock()) {
        NSMutableDictionary *state = IRLoadState();
        NSMutableDictionary *request = [self baseRequestWithState:state];
        request[@"appId"] = [@(appID) stringValue];
        request[@"externalVersionID"] = externalVersionID ?: @"";
        request[@"outputPath"] = outputPath ?: @"";

        NSDictionary *response = [self call:PancakeIPAToolDownload request:request error:error];
        if (!response) return nil;
        [self saveResponseState:response into:state];
        if (![response[@"success"] boolValue]) {
            if (error && !*error) *error = [self errorFromResponse:response];
            return nil;
        }
        NSString *dest = response[@"destinationPath"];
        return [dest length] ? dest : outputPath;
    }
}

#pragma mark - async wrappers

+ (void)dispatchMain:(void (^)(void))block {
    dispatch_async(dispatch_get_main_queue(), block);
}

+ (void)loginWithEmail:(NSString *)email
              password:(NSString *)password
              authCode:(NSString *)authCode
            completion:(void (^)(IRAccount *, NSError *))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *flightKey = [NSString stringWithFormat:@"%@|%@",
                               email ?: @"", authCode.length ? @"code" : @"nocode"];
        NSCondition *cond = IRLoginFlightCondition();
        IRAccount *account = nil;
        NSError *error = nil;
        BOOL leader = NO;
        NSUInteger myGeneration = 0;
        [cond lock];
        while (IRLoginFlightRunning) {
            if ([IRLoginFlightKey isEqualToString:flightKey]) {
                /* Follower: wait for the in-flight generation's result. */
                myGeneration = IRLoginFlightGeneration;
                while (IRLoginFlightResultGeneration < myGeneration) {
                    [cond wait];
                }
                account = IRLoginFlightAccount;
                error = IRLoginFlightError;
                [cond unlock];
                IRLogf(@"go-bridge: login coalesced onto in-flight call for %@", email ?: @"?");
                [self dispatchMain:^{ completion(account, error); }];
                return;
            }
            [cond wait];
        }
        IRLoginFlightGeneration++;
        myGeneration = IRLoginFlightGeneration;
        IRLoginFlightKey = flightKey;
        IRLoginFlightRunning = YES;
        leader = YES;
        [cond unlock];
        (void)leader;

        @try {
            account = [self loginWithEmail:email password:password authCode:authCode error:&error];
        } @catch (NSException *e) {
            /* Never leave followers waiting on a flight whose leader died. */
            account = nil;
            error = [NSError errorWithDomain:@"com.yuki1018.irewind.go" code:1
                                    userInfo:@{NSLocalizedDescriptionKey: e.reason ?: @"login exception"}];
        }

        [cond lock];
        IRLoginFlightAccount = account;
        IRLoginFlightError = error;
        IRLoginFlightResultGeneration = myGeneration;
        IRLoginFlightRunning = NO;
        IRLoginFlightKey = nil;
        [cond broadcast];
        [cond unlock];
        [self dispatchMain:^{ completion(account, error); }];
    });
}

+ (void)downloadForAppID:(int64_t)appID
       externalVersionID:(NSString *)externalVersionID
              outputPath:(NSString *)outputPath
                progress:(void (^)(double, int64_t))progress
              completion:(void (^)(NSString *, NSError *))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        /* The bridge reports no byte progress; poll the output file (the Go
         * downloader writes "<path>.tmp" during transfer, then patches into
         * the destination) and report indeterminate (-1) with the byte count
         * so the HUD can show how much has actually arrived. */
        dispatch_source_t timer = NULL;
        if (progress) {
            timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
            dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                                      500 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(timer, ^{
                int64_t bytes = 0;
                for (NSString *candidate in @[outputPath ?: @"", [outputPath stringByAppendingString:@".tmp"]]) {
                    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:candidate error:nil];
                    int64_t size = [attrs[NSFileSize] longLongValue];
                    if (size > bytes) bytes = size;
                }
                progress(-1, bytes);
            });
            dispatch_resume(timer);
        }
        NSError *error = nil;
        NSString *path = [self downloadSyncForAppID:appID
                                  externalVersionID:externalVersionID
                                         outputPath:outputPath
                                              error:&error];
        if (timer) dispatch_source_cancel(timer);
        [self dispatchMain:^{ completion(path, error); }];
    });
}

@end

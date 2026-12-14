#import "IRStoreClient.h"
#import "IRDevice.h"
#import "IRDownloader.h"
#import "IREndpoints.h"
#import "IRHTTP.h"
#import "IRLog.h"
#import "IRPaths.h"
#import "IRLocalize.h"
#import "IRGoBridge.h"
#import "IRVersionHistory.h"

static dispatch_queue_t IRStoreQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        /* Concurrent (was serial): a minutes-long download waits on a
         * semaphore inside its offMain block and used to block every other
         * store operation (search, version list, resolves) behind it.
         * Per-screen `working` flags already prevent same-instance overlap. */
        q = dispatch_queue_create("com.yuki1018.irewind.store", DISPATCH_QUEUE_CONCURRENT);
    });
    return q;
}

/* In-memory version-list cache (key: "<adamID>|<dsid>"). A version list
 * for an app does not change within a session, and reopening an app's
 * detail screen should be instant instead of a fresh store round-trip. */
static NSMutableDictionary<NSString *, NSArray<NSString *> *> *IRVersionCache(void) {
    static NSMutableDictionary<NSString *, NSArray<NSString *> *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    return cache;
}

static NSArray<NSString *> *IRCachedVersionIDs(NSString *key) {
    if (!key.length) return nil;
    @synchronized (IRVersionCache()) {
        return [IRVersionCache()[key] copy];
    }
}

static void IRCacheVersionIDs(NSString *key, NSArray<NSString *> *ids) {
    if (!key.length || !ids.count) return;
    @synchronized (IRVersionCache()) {
        IRVersionCache()[key] = [ids copy];
    }
}

/* Disk version-list cache (key: "<adamID>|<dsid>"): the Apple list for
 * a many-version app takes seconds through the Go engine (MZFinance
 * currently answers AMD-Action for this account), so a reopened detail
 * screen shows the cached list instantly and refreshes in the
 * background; the screen updates only if the ID list actually changed. */
static NSString *IRVersionListDiskPath(void) {
    return [[IRPaths work] stringByAppendingPathComponent:@"version-lists.json"];
}

static NSMutableDictionary<NSString *, NSArray<NSString *> *> *IRDiskVersionLists(void) {
    static NSMutableDictionary<NSString *, NSArray<NSString *> *> *lists;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lists = [NSMutableDictionary dictionary];
        NSData *data = [NSData dataWithContentsOfFile:IRVersionListDiskPath()];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if ([parsed isKindOfClass:NSDictionary.class]) {
            for (id key in parsed) {
                id ids = parsed[key];
                if ([ids isKindOfClass:NSArray.class]) lists[key] = ids;
            }
        }
    });
    return lists;
}

static NSArray<NSString *> *IRDiskCachedVersionIDs(NSString *key) {
    if (!key.length) return nil;
    @synchronized (IRDiskVersionLists()) {
        return [IRDiskVersionLists()[key] copy];
    }
}

static void IRStoreVersionIDsDisk(NSString *key, NSArray<NSString *> *ids) {
    if (!key.length || !ids.count) return;
    NSDictionary *snapshot = nil;
    @synchronized (IRDiskVersionLists()) {
        IRDiskVersionLists()[key] = [ids copy];
        snapshot = [IRDiskVersionLists() copy];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData *data = [NSJSONSerialization dataWithJSONObject:snapshot options:0 error:nil];
        if (data) [data writeToFile:IRVersionListDiskPath() atomically:YES];
    });
}

/* MZFinance currently answers AMD-Action for some accounts; remember
 * per account so reopening a list goes straight to the Go engine
 * instead of paying a doomed round-trip first. */
static NSString *IRMZAMDFailedDSID;
static BOOL IRMZKnownAMDBlocked(NSString *dsid) {
    @synchronized (IRVersionCache()) {
        return dsid.length && [IRMZAMDFailedDSID isEqualToString:dsid];
    }
}
static void IRMZNoteResult(NSString *dsid, NSError *error) {
    @synchronized (IRVersionCache()) {
        if (!error) {
            IRMZAMDFailedDSID = nil;
        } else if ([error.localizedDescription containsString:@"AMD-Action"]) {
            IRMZAMDFailedDSID = [dsid copy];
        }
    }
}

static NSArray<IRVersionInfo *> *IRVersionInfosFromIDs(NSArray<NSString *> *ids) {
    NSMutableArray<IRVersionInfo *> *out = [NSMutableArray arrayWithCapacity:ids.count];
    for (NSString *value in ids) {
        IRVersionInfo *v = [IRVersionInfo new];
        v.externalID = value;
        [out addObject:v];
    }
    return out;
}

/* Resolved display-version cache: externalID -> @{display, release}.
 * External IDs are globally unique, so no account keying needed. Filled by
 * fillVersionInfo: (one volumeStoreDownloadProduct per version). */
static NSMutableDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *IRResolvedVersionCache(void) {
    static NSMutableDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    return cache;
}

static NSString *IRResolvedCachePath(void) {
    return [[IRPaths work] stringByAppendingPathComponent:@"resolved-versions.json"];
}

/* Display-version results persist to disk (Caches dir) so a 600-version
 * app's resolution progress accumulates across visits instead of
 * restarting from zero every session. Loaded once, saved (debounced on a
 * serial queue) whenever a new entry lands. */
static dispatch_once_t IRResolvedCacheLoadOnce;
static void IRResolvedCacheLoadIfNeeded(void) {
    dispatch_once(&IRResolvedCacheLoadOnce, ^{
        NSData *data = [NSData dataWithContentsOfFile:IRResolvedCachePath()];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if ([parsed isKindOfClass:NSDictionary.class]) {
            @synchronized (IRResolvedVersionCache()) {
                for (id key in parsed) {
                    id entry = parsed[key];
                    if ([entry isKindOfClass:NSDictionary.class]) {
                        IRResolvedVersionCache()[key] = entry;
                    }
                }
            }
            IRLogf(@"resolve cache: loaded %lu entries from disk", (unsigned long)IRResolvedVersionCache().count);
        }
    });
}

static dispatch_queue_t IRResolvedCacheWriteQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.yuki1018.irewind.resolvedcache.write", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static BOOL IRApplyResolvedCache(IRVersionInfo *version) {
    IRResolvedCacheLoadIfNeeded();
    NSDictionary<NSString *, NSString *> *entry = nil;
    @synchronized (IRResolvedVersionCache()) {
        entry = [IRResolvedVersionCache()[version.externalID] copy];
    }
    if (!entry[@"display"].length) return NO;
    version.displayVersion = entry[@"display"];
    if (entry[@"release"].length) version.releaseDate = entry[@"release"];
    return YES;
}

static void IRCacheResolvedVersion(NSString *externalID, NSString *display, NSString *releaseDate) {
    if (!externalID.length || !display.length) return;
    IRResolvedCacheLoadIfNeeded();
    NSDictionary *snapshot = nil;
    NSMutableDictionary<NSString *, NSString *> *entry =
        [NSMutableDictionary dictionaryWithObject:display forKey:@"display"];
    if (releaseDate.length) entry[@"release"] = releaseDate;
    @synchronized (IRResolvedVersionCache()) {
        if (IRResolvedVersionCache().count > 60000) [IRResolvedVersionCache() removeAllObjects];
        IRResolvedVersionCache()[externalID] = [entry copy];
        snapshot = [IRResolvedVersionCache() copy];
    }
    NSDictionary *toWrite = snapshot;
    dispatch_async(IRResolvedCacheWriteQueue(), ^{
        NSData *data = [NSJSONSerialization dataWithJSONObject:toWrite options:0 error:nil];
        if (data) [data writeToFile:IRResolvedCachePath() atomically:YES];
    });
}

/* Batch variant for bulk display-version fill: one snapshot write for
 * the whole mapping instead of one per version. */
static void IRCacheResolvedVersions(NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *entries) {
    if (!entries.count) return;
    IRResolvedCacheLoadIfNeeded();
    NSDictionary *snapshot = nil;
    @synchronized (IRResolvedVersionCache()) {
        if (IRResolvedVersionCache().count > 60000) [IRResolvedVersionCache() removeAllObjects];
        [IRResolvedVersionCache() addEntriesFromDictionary:entries];
        snapshot = [IRResolvedVersionCache() copy];
    }
    NSDictionary *toWrite = snapshot;
    dispatch_async(IRResolvedCacheWriteQueue(), ^{
        NSData *data = [NSJSONSerialization dataWithJSONObject:toWrite options:0 error:nil];
        if (data) [data writeToFile:IRResolvedCachePath() atomically:YES];
    });
}

static NSError *IRError(IRStoreErrorCode code, NSString *message) {
    return [NSError errorWithDomain:@"com.yuki1018.irewind.store" code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"store error"}];
}

@interface IRStoreClient ()
@property (nonatomic, weak) IRDownloader *activeDownloader;
@property (nonatomic) BOOL cancelled;
@property (nonatomic) BOOL resolvesCancelled;
/* Fast version listing: one volumeStoreDownloadProduct request, whose
 * metadata carries softwareVersionExternalIdentifiers. Returns display
 * order (newest first) IRVersionInfo objects, nil+error on failure. */
- (nullable NSArray<IRVersionInfo *> *)mzFinanceVersionsForApp:(IRAppInfo *)app error:(NSError **)error;
/* Synchronous (background-queue) single-version resolve: one
 * volumeStoreDownloadProduct with externalVersionId; fills
 * displayVersion/releaseDate and the session cache. nil on success. */
- (nullable NSError *)fillVersionInfo:(IRVersionInfo *)version forApp:(IRAppInfo *)app;
/* Batch phases (background): Go chunk resolves, then MZFinance fallback. */
- (void)resolveViaGoChunks:(NSArray<IRVersionInfo *> *)pending
                    forApp:(IRAppInfo *)app
                perVersion:(nullable void (^)(IRVersionInfo *version))perVersion
                completion:(nullable void (^)(void))completion;
- (void)resolveViaMZ:(NSArray<IRVersionInfo *> *)pending
            forApp:(IRAppInfo *)app
        perVersion:(nullable void (^)(IRVersionInfo *version))perVersion
        completion:(nullable void (^)(void))completion;
@end

@implementation IRStoreClient

- (instancetype)initWithAccount:(IRAccount *)account {
    self = [super init];
    if (self) {
        _account = account;
    }
    return self;
}

#pragma mark - public

- (void)search:(NSString *)term completion:(IRAppsHandler)completion {
    if (term.length == 0) {
        completion(@[], IRError(IRStoreErrorStoreMessage, @"empty search"));
        return;
    }
    [self offMain:^{
        NSError *error = nil;
        NSArray *apps = [self publicSearch:term error:&error];
        [self main:^{ completion(apps, error); }];
    }];
}

- (void)lookupBundleID:(NSString *)bundleID completion:(IRAppsHandler)completion {
    if (bundleID.length == 0) {
        completion(@[], IRError(IRStoreErrorStoreMessage, @"empty bundle id"));
        return;
    }
    [self offMain:^{
        NSError *error = nil;
        NSArray *apps = [self publicLookup:bundleID error:&error];
        [self main:^{ completion(apps, error); }];
    }];
}

- (void)listVersionsForApp:(IRAppInfo *)app completion:(IRVersionsHandler)completion {
    [self listVersionsForApp:app completion:completion bulkFill:nil];
}

- (void)listVersionsForApp:(IRAppInfo *)app
                completion:(IRVersionsHandler)completion
                  bulkFill:(void (^)(NSUInteger filled, NSUInteger unresolved))bulkFill {
    NSDate *startedAt = [NSDate date];
    [self offMain:^{
        NSString *cacheKey = (app.adamID > 0 && self.account.dsid.length)
            ? [NSString stringWithFormat:@"%lld|%@", (long long)app.adamID, self.account.dsid]
            : nil;
        NSArray<NSString *> *cachedIDs = IRCachedVersionIDs(cacheKey);
        BOOL fromMemory = cachedIDs.count > 0;
        if (!cachedIDs.count) cachedIDs = IRDiskCachedVersionIDs(cacheKey);
        NSArray<IRVersionInfo *> *cachedVersions = nil;
        if (cachedIDs.count) {
            cachedVersions = IRVersionInfosFromIDs(cachedIDs);
            BOOL allResolved = YES;
            for (IRVersionInfo *v in cachedVersions) {
                if (!IRApplyResolvedCache(v)) allResolved = NO;
            }
            if (fromMemory && allResolved) {
                [self main:^{
                    completion(cachedVersions, nil);
                    if (bulkFill) bulkFill(0, 0);
                }];
                return;
            }
            IRLogf(@"store: version list %@ cache hit for %@ (%lu versions); refreshing in background",
                   fromMemory ? @"memory" : @"disk", app.bundleID,
                   (unsigned long)cachedVersions.count);
        }

        /* Bulk display versions fill in asynchronously (IRVersionHistory);
         * the list itself always comes from Apple, and a cached list is
         * replaced only if the refresh changed it. */
        NSObject *stateLock = [NSObject new];
        __block NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *bulk = nil;
        __block BOOL bulkDone = NO;
        __block NSArray<IRVersionInfo *> *readyVersions = cachedVersions;
        __block BOOL bulkApplied = NO;
        void (^applyBulkIfReady)(void) = ^{
            NSArray<IRVersionInfo *> *target = nil;
            NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *mapping = nil;
            @synchronized (stateLock) {
                if (!bulkDone || !readyVersions || bulkApplied) return;
                bulkApplied = YES;
                target = readyVersions;
                mapping = bulk;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                NSUInteger filled = 0;
                NSUInteger unresolved = 0;
                NSMutableDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *toCache =
                    [NSMutableDictionary dictionary];
                for (IRVersionInfo *v in target) {
                    if (v.displayVersion.length) continue;
                    /* Previously resolved (Go Info.plist / MZFinance
                     * metadata) values are authoritative and win over
                     * the bulk mapping. */
                    if (IRApplyResolvedCache(v)) continue;
                    NSDictionary<NSString *, NSString *> *entry = mapping[v.externalID];
                    if (entry[@"display"].length) {
                        v.displayVersion = entry[@"display"];
                        if (entry[@"release"].length) v.releaseDate = entry[@"release"];
                        toCache[v.externalID] = entry;
                        filled++;
                    } else {
                        unresolved++;
                    }
                }
                IRCacheResolvedVersions(toCache);
                IRLogf(@"store: display versions for %@ bulk-filled %lu/%lu (%lu left for per-version resolve, %.1fs)",
                       app.bundleID, (unsigned long)filled, (unsigned long)target.count,
                       (unsigned long)unresolved, -[startedAt timeIntervalSinceNow]);
                if (bulkFill) bulkFill(filled, unresolved);
            });
        };
        [IRVersionHistory fetchDisplayVersionsForAppID:app.adamID
                                               country:[IRDevice countryCode]
                                            completion:^(NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *byExternalID) {
            @synchronized (stateLock) {
                bulk = byExternalID;
                bulkDone = YES;
            }
            applyBulkIfReady();
        }];

        if (cachedVersions) {
            NSArray<IRVersionInfo *> *deliver = cachedVersions;
            [self main:^{ completion(deliver, nil); }];
            applyBulkIfReady();
        }

        /* Refresh the authoritative list. Fast path first: MZFinance
         * volumeStoreDownloadProduct is a single request and its
         * response metadata already lists every version — unless this
         * account is known to get AMD-Action from it, in which case go
         * straight to the Go engine. */
        NSArray<IRVersionInfo *> *versions = nil;
        NSError *mzError = nil;
        NSError *goError = nil;
        if (!IRMZKnownAMDBlocked(self.account.dsid)) {
            NSArray<IRVersionInfo *> *mzVersions = [self mzFinanceVersionsForApp:app error:&mzError];
            IRMZNoteResult(self.account.dsid, mzVersions.count ? nil : mzError);
            if (mzVersions.count) {
                IRLogf(@"store: versions for %@ via MZFinance fast path (%lu)", app.bundleID, (unsigned long)mzVersions.count);
                versions = mzVersions;
            } else {
                IRLogf(@"store: MZFinance version list failed (%@); trying Go bridge",
                       mzError.localizedDescription ?: @"unknown");
            }
        }
        if (!versions && [IRGoBridge isAvailable] && [IRGoBridge hasSession]) {
            /* Bounded wait so a stalled bridge cannot pin this screen forever. */
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block NSArray<NSString *> *ids = nil;
            __block NSError *bridgeError = nil;
            int64_t appID = app.adamID;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                ids = [IRGoBridge listVersionsSyncForAppID:appID error:&bridgeError];
                dispatch_semaphore_signal(sem);
            });
            if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 360 * NSEC_PER_SEC)) != 0) {
                IRLogf(@"store: go listVersions timed out");
                goError = IRError(IRStoreErrorMalformedResponse, @"go listVersions timed out");
                ids = nil;
            } else {
                goError = bridgeError;
            }
            if (ids.count) {
                NSMutableArray<NSString *> *displayIDs = [NSMutableArray arrayWithCapacity:ids.count];
                for (NSString *value in [ids reverseObjectEnumerator]) [displayIDs addObject:value];
                versions = IRVersionInfosFromIDs(displayIDs);
            } else {
                IRLogf(@"store: go listVersions failed (%@)", goError.localizedDescription ?: @"unknown");
            }
        }

        if (!versions.count) {
            if (cachedVersions) {
                /* Cached list already on screen; a failed refresh only
                 * loses freshness, not the list. */
                IRLogf(@"store: version list refresh failed for %@; keeping cached list", app.bundleID);
                return;
            }
            NSError *finalError = mzError ?: goError
                ?: IRError(IRStoreErrorMalformedResponse, @"no version identifiers");
            [self main:^{ completion(nil, finalError); }];
            return;
        }

        NSMutableArray<NSString *> *freshIDs = [NSMutableArray arrayWithCapacity:versions.count];
        for (IRVersionInfo *v in versions) [freshIDs addObject:v.externalID];
        IRCacheVersionIDs(cacheKey, freshIDs);
        IRStoreVersionIDsDisk(cacheKey, freshIDs);
        IRLogf(@"store: version list for %@ ready (%lu versions, %.1fs)",
               app.bundleID, (unsigned long)versions.count, -[startedAt timeIntervalSinceNow]);

        if (cachedVersions && [freshIDs isEqualToArray:cachedIDs]) {
            /* Unchanged: cached objects stay on screen. */
            applyBulkIfReady();
            return;
        }
        for (IRVersionInfo *v in versions) {
            if (!v.displayVersion.length) (void)IRApplyResolvedCache(v);
        }
        @synchronized (stateLock) {
            readyVersions = versions;
            bulkApplied = NO;
        }
        NSArray<IRVersionInfo *> *result = versions;
        [self main:^{ completion(result, nil); }];
        applyBulkIfReady();
    }];
}

- (NSArray<IRVersionInfo *> *)mzFinanceVersionsForApp:(IRAppInfo *)app error:(NSError **)error {
    NSError *requestError = nil;
    NSDictionary *response = [self downloadProductForApp:app externalID:nil error:&requestError];
    if (!response) {
        if (error) *error = requestError ?: IRError(IRStoreErrorMalformedResponse, @"no response");
        return nil;
    }
    NSError *storeError = [self errorFromResponse:response];
    if (storeError) {
        if (error) *error = storeError;
        return nil;
    }
    NSArray *songs = response[@"songList"];
    if (![songs isKindOfClass:NSArray.class] || songs.count == 0) {
        if (error) *error = IRError(IRStoreErrorMalformedResponse, @"no songList");
        return nil;
    }
    NSDictionary *metadata = songs[0][@"metadata"];
    NSArray *identifiers = [metadata isKindOfClass:NSDictionary.class] ? metadata[@"softwareVersionExternalIdentifiers"] : nil;
    if (![identifiers isKindOfClass:NSArray.class] || identifiers.count == 0) {
        if (error) *error = IRError(IRStoreErrorMalformedResponse, @"no version identifiers");
        return nil;
    }
    NSMutableArray<IRVersionInfo *> *out = [NSMutableArray array];
    for (id value in [identifiers reverseObjectEnumerator]) {
        IRVersionInfo *v = [IRVersionInfo new];
        v.externalID = [value description];
        [out addObject:v];
    }
    return out;
}

- (NSError *)fillVersionInfo:(IRVersionInfo *)version forApp:(IRAppInfo *)app {
    if (IRApplyResolvedCache(version)) return nil;
    NSError *error = nil;
    NSDictionary *response = [self downloadProductForApp:app externalID:version.externalID error:&error];
    if (!response) {
        IRLogf(@"resolve %@ failed: %@", version.externalID, error.localizedDescription ?: @"no response");
        return error ?: IRError(IRStoreErrorMalformedResponse, @"no response");
    }
    NSError *storeError = [self errorFromResponse:response];
    if (storeError) {
        IRLogf(@"resolve %@ failed: %@", version.externalID, storeError.localizedDescription);
        return storeError;
    }
    NSArray *songs = response[@"songList"];
    NSDictionary *metadata = [songs isKindOfClass:NSArray.class] && songs.count ? songs[0][@"metadata"] : nil;
    if ([metadata isKindOfClass:NSDictionary.class]) {
        NSString *display = metadata[@"bundleShortVersionString"];
        if ([display isKindOfClass:NSString.class] || [display isKindOfClass:NSNumber.class]) {
            version.displayVersion = [display description];
        }
        id release = metadata[@"releaseDate"];
        if ([release isKindOfClass:NSString.class]) version.releaseDate = release;
    }
    if (!version.displayVersion.length) {
        /* The download API's metadata often lacks (or stales) the display
         * string for pinned versions — upstream ipatool reads the IPA's
         * Info.plist instead (see Go resolve path). */
        IRLogf(@"resolve %@ metadata has no display version (keys=%lu)",
               version.externalID, (unsigned long)([metadata isKindOfClass:NSDictionary.class] ? metadata.count : 0));
    }
    IRCacheResolvedVersion(version.externalID, version.displayVersion, version.releaseDate);
    return nil;
}

/* Apply one Go-resolved entry (display + release date) and cache it. */
- (BOOL)applyGoResolvedEntry:(NSDictionary *)entry toVersion:(IRVersionInfo *)version {
    NSString *display = [entry[@"displayVersion"] isKindOfClass:NSString.class] ? entry[@"displayVersion"] : nil;
    if (!display.length) return NO;
    version.displayVersion = display;
    NSString *release = [entry[@"releaseDate"] isKindOfClass:NSString.class] ? entry[@"releaseDate"] : nil;
    if (release.length) {
        /* Bridge sends RFC3339; UI shows the date part only. */
        version.releaseDate = release.length >= 10 ? [release substringToIndex:10] : release;
    }
    IRCacheResolvedVersion(version.externalID, version.displayVersion, version.releaseDate);
    return YES;
}

- (void)cancelResolves {
    self.resolvesCancelled = YES;
}

- (void)resolveVersion:(IRVersionInfo *)version
                forApp:(IRAppInfo *)app
            completion:(IRVersionHandler)completion {
    [self offMain:^{
        /* Go first: reads the IPA's Info.plist (authoritative). MZFinance
         * metadata is only a fallback (can be stale/absent). */
        if ([IRGoBridge isAvailable] && [IRGoBridge hasSession]) {
            NSError *goError = nil;
            NSDictionary *results = [IRGoBridge resolveVersionsSyncForAppID:app.adamID
                                                               externalIDs:@[version.externalID ?: @""]
                                                                     error:&goError];
            if ([self applyGoResolvedEntry:results[version.externalID] toVersion:version]) {
                [self main:^{ completion(version, nil); }];
                return;
            }
            IRLogf(@"resolve %@ via Go missed (%@); falling back to MZFinance metadata",
                   version.externalID, goError.localizedDescription ?: @"no display version");
        }
        NSError *error = [self fillVersionInfo:version forApp:app];
        if (error) {
            [self main:^{ completion(nil, error); }];
            return;
        }
        [self main:^{ completion(version, nil); }];
    }];
}

- (void)resolveViaGoChunks:(NSArray<IRVersionInfo *> *)pending
                    forApp:(IRAppInfo *)app
                perVersion:(void (^)(IRVersionInfo *version))perVersion
                completion:(void (^)(void))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        const NSUInteger chunkSize = 2;
        for (NSUInteger start = 0; start < pending.count; start += chunkSize) {
            if (self.resolvesCancelled) {
                IRLogf(@"resolve via Go: cancelled after %lu/%lu", (unsigned long)start, (unsigned long)pending.count);
                break;
            }
            NSRange range = NSMakeRange(start, MIN(chunkSize, pending.count - start));
            NSArray<IRVersionInfo *> *chunk = [pending subarrayWithRange:range];
            NSMutableArray<NSString *> *ids = [NSMutableArray arrayWithCapacity:chunk.count];
            for (IRVersionInfo *v in chunk) [ids addObject:v.externalID ?: @""];
            NSError *goError = nil;
            NSDictionary *results = [IRGoBridge resolveVersionsSyncForAppID:app.adamID
                                                               externalIDs:ids
                                                                     error:&goError];
            if (!results) {
                IRLogf(@"resolve via Go chunk (%lu ids) failed: %@", (unsigned long)ids.count,
                       goError.localizedDescription ?: @"unknown");
                continue;
            }
            for (IRVersionInfo *v in chunk) {
                if ([self applyGoResolvedEntry:results[v.externalID] toVersion:v] && perVersion) {
                    IRVersionInfo *resolved = v;
                    dispatch_async(dispatch_get_main_queue(), ^{ perVersion(resolved); });
                }
            }
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), completion);
    });
}

- (void)resolveViaMZ:(NSArray<IRVersionInfo *> *)pending
            forApp:(IRAppInfo *)app
        perVersion:(void (^)(IRVersionInfo *version))perVersion
        completion:(void (^)(void))completion {
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_semaphore_t slots = dispatch_semaphore_create(6);
    for (IRVersionInfo *version in pending) {
        dispatch_group_enter(group);
        dispatch_async(queue, ^{
            dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
            if (!self.resolvesCancelled) (void)[self fillVersionInfo:version forApp:app];
            dispatch_semaphore_signal(slots);
            if (perVersion) {
                IRVersionInfo *resolved = version;
                dispatch_async(dispatch_get_main_queue(), ^{ perVersion(resolved); });
            }
            dispatch_group_leave(group);
        });
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        if (completion) completion();
    });
}

- (void)resolveVersions:(NSArray<IRVersionInfo *> *)versions
                 forApp:(IRAppInfo *)app
             perVersion:(void (^)(IRVersionInfo *version))perVersion
             completion:(void (^)(void))completion {
    self.resolvesCancelled = NO;
    NSMutableArray<IRVersionInfo *> *pending = [NSMutableArray array];
    for (IRVersionInfo *version in versions) {
        if (version.displayVersion.length) continue;
        if (IRApplyResolvedCache(version)) {
            if (perVersion) {
                IRVersionInfo *resolved = version;
                dispatch_async(dispatch_get_main_queue(), ^{ perVersion(resolved); });
            }
        } else {
            [pending addObject:version];
        }
    }
    if (!pending.count) {
        if (completion) dispatch_async(dispatch_get_main_queue(), completion);
        return;
    }
    NSArray<IRVersionInfo *> *pendingCopy = [pending copy];
    if ([IRGoBridge isAvailable] && [IRGoBridge hasSession]) {
        /* Primary: Go engine reads each IPA's Info.plist (authoritative,
         * and works for pinned versions whose download-API metadata has
         * no/stale display string). MZFinance metadata fills any gaps. */
        __weak typeof(self) weakSelf = self;
        [self resolveViaGoChunks:pendingCopy
                          forApp:app
                      perVersion:perVersion
                      completion:^{
                          typeof(self) self2 = weakSelf;
                          if (self2.resolvesCancelled) {
                              if (completion) completion();
                              return;
                          }
                          NSMutableArray<IRVersionInfo *> *remaining = [NSMutableArray array];
                          for (IRVersionInfo *v in pendingCopy) {
                              if (!v.displayVersion.length) [remaining addObject:v];
                          }
                          if (!remaining.count) {
                              if (completion) completion();
                              return;
                          }
                          IRLogf(@"resolve: Go left %lu unresolved; MZFinance fallback (metadata may be stale/absent)",
                                 (unsigned long)remaining.count);
                          [self2 resolveViaMZ:remaining forApp:app perVersion:perVersion completion:completion];
                      }];
        return;
    }
    [self resolveViaMZ:pendingCopy forApp:app perVersion:perVersion completion:completion];
}

- (void)downloadApp:(IRAppInfo *)app
            version:(IRVersionInfo *)version
           progress:(void (^)(double, int64_t))progress
         completion:(IRPathHandler)completion {
    [self offMain:^{
        /* Preferred: embedded ipatool engine. It resolves the exact external
         * version, acquires a free license only when Apple verifies the app
         * is free, downloads + verifies the IPA (incl. FairPlay sinf prep).
         * Progress is indeterminate (-1) because the bridge reports no byte
         * counts; the HUD shows a spinner instead of a frozen 0% bar. */
        if ([IRGoBridge isAvailable] && [IRGoBridge hasSession]) {
            NSString *display = version.displayVersion.length ? version.displayVersion : version.externalID;
            NSString *name = [NSString stringWithFormat:@"%@_%lld_%@.ipa",
                              app.bundleID, (long long)app.adamID, display];
            NSString *path = [[IRPaths downloads] stringByAppendingPathComponent:name];
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block NSString *goPath = nil;
            __block NSError *goError = nil;
            NSDate *downloadStartedAt = [NSDate date];
            __block BOOL loggedFirstBytes = NO;
            IRLogf(@"store: go download start %@ %@ (bridge queue may wait behind resolves)",
                   app.bundleID, version.externalID);
            [IRGoBridge downloadForAppID:app.adamID
                       externalVersionID:version.externalID
                              outputPath:path
                                progress:^(double fraction, int64_t bytes) {
                                    if (bytes > 0 && !loggedFirstBytes) {
                                        loggedFirstBytes = YES;
                                        IRLogf(@"store: go download first bytes after %.1fs",
                                               -[downloadStartedAt timeIntervalSinceNow]);
                                    }
                                    if (progress) progress(fraction, bytes);
                                }
                              completion:^(NSString *p, NSError *e) {
                                  goPath = p;
                                  goError = e;
                                  dispatch_semaphore_signal(sem);
                              }];
            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
            if (!goError && goPath.length) {
                [self main:^{ completion(goPath, nil); }];
                return;
            }
            IRLogf(@"store: go download failed (%@); falling back to MZFinance", goError.localizedDescription ?: @"unknown");
        }
        NSError *error = nil;
        NSDictionary *response = [self downloadProductForApp:app externalID:version.externalID error:&error];
        if (!response) {
            [self main:^{ completion(nil, error); }];
            return;
        }

        NSError *storeError = [self errorFromResponse:response];
        if (storeError && storeError.code == IRStoreErrorLicenseRequired && app.price <= 0) {
            NSError *purchaseError = [self purchaseApp:app];
            if (purchaseError && purchaseError.code != IRStoreErrorNotOwned) {
                [self main:^{ completion(nil, purchaseError); }];
                return;
            }
            response = [self downloadProductForApp:app externalID:version.externalID error:&error];
            storeError = response ? [self errorFromResponse:response] : error;
        }
        if (storeError) {
            [self main:^{ completion(nil, storeError); }];
            return;
        }

        NSArray *songs = response[@"songList"];
        NSDictionary *item = [songs isKindOfClass:NSArray.class] && songs.count ? songs[0] : nil;
        NSString *urlString = item[@"URL"];
        if (![urlString isKindOfClass:NSString.class] || urlString.length == 0) {
            [self main:^{ completion(nil, IRError(IRStoreErrorNoURL, @"download response has no URL")); }];
            return;
        }
        NSURL *url = [NSURL URLWithString:urlString];
        if (![url.scheme isEqualToString:@"https"]) {
            [self main:^{ completion(nil, IRError(IRStoreErrorNoURL, @"non-https download URL")); }];
            return;
        }

        NSString *display = version.displayVersion.length ? version.displayVersion : version.externalID;
        NSString *name = [NSString stringWithFormat:@"%@_%lld_%@.ipa",
                          app.bundleID, (long long)app.adamID, display];
        NSString *path = [[IRPaths downloads] stringByAppendingPathComponent:name];
        IRLogf(@"download %@ -> %@", urlString, path);

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSError *downloadError = nil;
        IRDownloader *downloader = [IRDownloader downloadURL:url toPath:path
            progress:^(int64_t written, int64_t expected) {
                if (progress) {
                    double f = expected > 0 ? (double)written / (double)expected : -1;
                    dispatch_async(dispatch_get_main_queue(), ^{ progress(f, written); });
                }
            }
            completion:^(NSError *e) {
                downloadError = e;
                dispatch_semaphore_signal(sem);
            }];
        self.activeDownloader = downloader;
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        self.activeDownloader = nil;

        [self main:^{ completion(downloadError ? nil : path, downloadError); }];
    }];
}

- (void)cancel {
    self.cancelled = YES;
    [self.activeDownloader cancel];
}

#pragma mark - public API (blocking, off-main)

- (nullable NSArray<IRAppInfo *> *)publicSearch:(NSString *)term error:(NSError **)error {
    NSURLComponents *c = [NSURLComponents componentsWithString:@"https://itunes.apple.com/search"];
    c.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"term" value:term],
        [NSURLQueryItem queryItemWithName:@"entity" value:@"software"],
        [NSURLQueryItem queryItemWithName:@"media" value:@"software"],
        [NSURLQueryItem queryItemWithName:@"limit" value:@"25"],
        [NSURLQueryItem queryItemWithName:@"country" value:[IRDevice countryCode]],
    ];
    return [self appsFromURL:c.URL error:error];
}

- (nullable NSArray<IRAppInfo *> *)publicLookup:(NSString *)bundleID error:(NSError **)error {
    NSURLComponents *c = [NSURLComponents componentsWithString:@"https://itunes.apple.com/lookup"];
    c.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"bundleId" value:bundleID],
        [NSURLQueryItem queryItemWithName:@"entity" value:@"software"],
        [NSURLQueryItem queryItemWithName:@"media" value:@"software"],
        [NSURLQueryItem queryItemWithName:@"limit" value:@"1"],
        [NSURLQueryItem queryItemWithName:@"country" value:[IRDevice countryCode]],
    ];
    return [self appsFromURL:c.URL error:error];
}

- (nullable NSArray<IRAppInfo *> *)appsFromURL:(NSURL *)url error:(NSError **)error {
    NSURLRequest *request = [NSURLRequest requestWithURL:url];
    IRHTTPResult *r = [IRHTTP sendSync:request error:error];
    if (!r) return nil;
    if (r.status != 200) {
        if (error) *error = IRError(IRStoreErrorMalformedResponse,
                                    [NSString stringWithFormat:@"HTTP %ld", (long)r.status]);
        return nil;
    }
    id json = [IRHTTP json:r.body error:error];
    if (![json isKindOfClass:NSDictionary.class]) return nil;
    NSArray *results = json[@"results"];
    if (![results isKindOfClass:NSArray.class]) {
        if (error) *error = IRError(IRStoreErrorMalformedResponse, @"no results");
        return nil;
    }
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *entry in results) {
        IRAppInfo *app = [IRAppInfo appFromLookup:entry];
        if (app) [out addObject:app];
    }
    return out;
}

#pragma mark - private Store protocol

- (NSURLRequest *)privateRequestWithPath:(NSString *)path body:(NSDictionary *)body {
    NSString *guid = [IRDevice guid];
    NSString *url = [NSString stringWithFormat:@"https://%@%@?guid=%@", IRPrivateStoreHost, path, guid];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/x-apple-plist" forHTTPHeaderField:@"Content-Type"];
    [request setValue:IRStoreUserAgent forHTTPHeaderField:@"User-Agent"];
    [request setValue:self.account.dsid forHTTPHeaderField:@"X-Dsid"];
    [request setValue:self.account.dsid forHTTPHeaderField:@"iCloud-DSID"];
    [request setValue:self.account.passwordToken forHTTPHeaderField:@"X-Token"];
    [request setValue:[IRDevice normalizedStoreFront:self.account.storeFront]
   forHTTPHeaderField:@"X-Apple-Store-Front"];
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:body
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:&error];
    if (data) request.HTTPBody = data;
    return request;
}

- (nullable NSDictionary *)downloadProductForApp:(IRAppInfo *)app
                                      externalID:(nullable NSString *)externalID
                                           error:(NSError **)error {
    NSMutableDictionary *body = [@{
        @"creditDisplay": @"",
        @"guid": [IRDevice guid],
        @"salableAdamId": @(app.adamID),
        @"serialNumber": @"0",
    } mutableCopy];
    if (externalID.length) body[@"externalVersionId"] = externalID;

    NSURLRequest *request = [self privateRequestWithPath:IRDownloadProductPath body:body];
    IRHTTPResult *r = [IRHTTP sendSync:request error:error];
    if (!r) return nil;
    id plist = [IRHTTP propertyList:r.body error:error];
    if (![plist isKindOfClass:NSDictionary.class]) {
        if (error && !*error) *error = IRError(IRStoreErrorMalformedResponse,
                                               [NSString stringWithFormat:@"HTTP %ld", (long)r.status]);
        return nil;
    }
    return plist;
}

- (nullable NSError *)errorFromResponse:(NSDictionary *)response {
    NSString *failure = [response[@"failureType"] description];
    NSString *message = [response[@"customerMessage"] description];
    if (message == (id)NSNull.null) message = nil;

    if ([failure isEqualToString:IRFailurePasswordTokenExpired] ||
        [failure isEqualToString:IRFailureSignInRequired]) {
        return IRError(IRStoreErrorSessionExpired, IRLocalized(@"store.sessionExpired"));
    }
    if ([failure isEqualToString:IRFailureLicenseNotFound]) {
        return IRError(IRStoreErrorLicenseRequired, IRLocalized(@"store.licenseRequired"));
    }
    if ([message isKindOfClass:NSString.class] && message.length) {
        return IRError(IRStoreErrorStoreMessage, message);
    }
    if ([failure isKindOfClass:NSString.class] && failure.length && ![failure isEqualToString:@"(null)"]) {
        return IRError(IRStoreErrorStoreMessage,
                       [NSString stringWithFormat:@"Store error %@", failure]);
    }
    return nil;
}

- (nullable NSError *)purchaseApp:(IRAppInfo *)app {
    NSURLRequest *request = [self privateRequestWithPath:IRPurchasePath body:@{
        @"appExtVrsId": @"0",
        @"hasAskedToFulfillPreorder": @"true",
        @"buyWithoutAuthorization": @"true",
        @"hasDoneAgeCheck": @"true",
        @"guid": [IRDevice guid],
        @"needDiv": @"0",
        @"origPage": [NSString stringWithFormat:@"Software-%lld", (long long)app.adamID],
        @"origPageLocation": @"Buy",
        @"price": @"0",
        @"pricingParameters": @"STDQ",
        @"productType": @"C",
        @"salableAdamId": @(app.adamID),
    }];
    IRHTTPResult *r = [IRHTTP sendSync:request error:nil];
    if (!r) return IRError(IRStoreErrorPurchaseFailed, IRLocalized(@"store.purchaseFailed"));
    id plist = [IRHTTP propertyList:r.body error:nil];
    if (![plist isKindOfClass:NSDictionary.class]) {
        return IRError(IRStoreErrorPurchaseFailed, IRLocalized(@"store.purchaseFailed"));
    }
    NSDictionary *response = plist;

    if ([self recoverStoreFrontFromPurchase:response]) {
        return [self purchaseApp:app];
    }

    NSString *failure = [response[@"failureType"] description];
    NSString *docType = [response[@"jingleDocType"] description];
    NSNumber *status = response[@"status"];

    if ([failure isEqualToString:IRFailureLicenseAlreadyExists] ||
        ([docType isEqualToString:@"purchaseSuccess"] && status.integerValue == 0)) {
        return nil;
    }
    if ([failure isEqualToString:IRFailurePasswordTokenExpired] ||
        [failure isEqualToString:IRFailureSignInRequired]) {
        return IRError(IRStoreErrorSessionExpired, IRLocalized(@"store.sessionExpired"));
    }
    NSString *message = [response[@"customerMessage"] description];
    if ([message isKindOfClass:NSString.class] && message.length) {
        return IRError(IRStoreErrorNotOwned, message);
    }
    return IRError(IRStoreErrorPurchaseFailed, IRLocalized(@"store.purchaseFailed"));
}

- (BOOL)recoverStoreFrontFromPurchase:(NSDictionary *)response {
    if (![[response[@"failureType"] description] isEqualToString:@"-128"]) return NO;
    NSDictionary *metrics = response[@"metrics"];
    if (![metrics[@"dialogId"] isEqualToString:@"MZCommerce.CountryMismatch"]) return NO;
    NSDictionary *action = response[@"dialog"][@"okButtonAction"];
    NSString *urlString = action[@"url"];
    if (![urlString isKindOfClass:NSString.class]) return NO;

    NSURLComponents *components = [NSURLComponents componentsWithString:urlString];
    NSString *dsf = nil;
    for (NSURLQueryItem *item in components.queryItems) {
        if ([item.name isEqualToString:@"dsf"]) dsf = item.value;
    }
    if (!dsf.length) return NO;

    NSString *current = [IRDevice normalizedStoreFront:self.account.storeFront];
    NSString *suffix = @"-1,29";
    NSRange dash = [current rangeOfString:@"-"];
    if (dash.location != NSNotFound) suffix = [current substringFromIndex:dash.location];
    self.account.storeFront = [dsf stringByAppendingString:suffix];
    IRLogf(@"storefront corrected to %@", self.account.storeFront);
    return YES;
}

#pragma mark - threading helpers

- (void)offMain:(dispatch_block_t)block {
    dispatch_async(IRStoreQueue(), block);
}

- (void)main:(dispatch_block_t)block {
    dispatch_async(dispatch_get_main_queue(), block);
}

@end

#import "IRVersionHistory.h"
#import "IREndpoints.h"
#import "IRHTTP.h"
#import "IRLog.h"

/* Session cache: "<appID>|<country>" -> mapping. A mapping does not
 * change within a session, and reopening a detail screen should not
 * re-hit the upstreams (the history API rate-limits). Empty results
 * are not cached so a transient failure retries on the next open. */
static NSMutableDictionary<NSString *, NSDictionary *> *IRHistoryCache(void) {
    static NSMutableDictionary<NSString *, NSDictionary *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    return cache;
}

static NSMutableURLRequest *IRHistoryRequest(NSString *url) {
    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
                                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                            timeoutInterval:15];
    [request setValue:@"Mozilla/5.0" forHTTPHeaderField:@"User-Agent"];
    return request;
}

/* Bilin: { code, total, data: [{ bundle_version, external_identifier,
 * size, created_at }] }. created_at is a first-seen timestamp, not a
 * release date, so it is deliberately not surfaced as one. */
static NSDictionary<NSString *, NSString *> *IRParseBilinHistory(NSData *data) {
    id json = [IRHTTP json:data error:nil];
    NSArray *list = nil;
    if ([json isKindOfClass:NSDictionary.class]) {
        list = [json[@"data"] isKindOfClass:NSArray.class] ? json[@"data"] : nil;
    } else if ([json isKindOfClass:NSArray.class]) {
        list = json;
    }
    if (!list) return @{};
    NSMutableDictionary<NSString *, NSString *> *out = [NSMutableDictionary dictionary];
    for (id entry in list) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        id display = entry[@"bundle_version"];
        id external = entry[@"external_identifier"];
        if (!([display isKindOfClass:NSString.class] || [display isKindOfClass:NSNumber.class])) continue;
        if (!([external isKindOfClass:NSString.class] || [external isKindOfClass:NSNumber.class])) continue;
        NSString *displayString = [display description];
        NSString *externalString = [external description];
        if (displayString.length && externalString.length) {
            out[externalString] = displayString;
        }
    }
    return out;
}

/* "バージョン26.19.0" / "Version 26.19.0" -> "26.19.0" */
static NSString *IRBareVersionString(NSString *raw) {
    if (![raw isKindOfClass:NSString.class]) return nil;
    NSUInteger i = 0;
    while (i < raw.length && !isdigit([raw characterAtIndex:i])) i++;
    NSString *bare = [[raw substringFromIndex:i]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    return bare.length ? bare : nil;
}

static NSString *IRDateString(NSString *raw) {
    if (![raw isKindOfClass:NSString.class] || raw.length < 10) return nil;
    /* ISO timestamps ("2026-11-25T02:03:34Z") and plain dates both start
     * with yyyy-MM-dd; the UI shows the date part only. */
    unichar c4 = [raw characterAtIndex:4];
    unichar c7 = [raw characterAtIndex:7];
    if (c4 == '-' && c7 == '-') return [raw substringToIndex:10];
    /* Product-page shelf dates look like
     * "Wed Nov 25 2026 02:03:34 GMT+0000 (Coordinated Universal Time)".
     * The UI shows the (UTC) date part only, so extract it directly. */
    static NSRegularExpression *monthDayYear;
    static NSDictionary<NSString *, NSNumber *> *months;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        monthDayYear = [NSRegularExpression
            regularExpressionWithPattern:@"(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\\s+(\\d{1,2})\\s+(\\d{4})"
                                 options:0 error:nil];
        months = @{@"Jan": @1, @"Feb": @2, @"Mar": @3, @"Apr": @4,
                   @"May": @5, @"Jun": @6, @"Jul": @7, @"Aug": @8,
                   @"Sep": @9, @"Oct": @10, @"Nov": @11, @"Dec": @12};
    });
    NSTextCheckingResult *match =
        [monthDayYear firstMatchInString:raw options:0 range:NSMakeRange(0, raw.length)];
    if (!match) return nil;
    NSString *month = [raw substringWithRange:[match rangeAtIndex:1]];
    NSInteger day = [[raw substringWithRange:[match rangeAtIndex:2]] integerValue];
    NSInteger year = [[raw substringWithRange:[match rangeAtIndex:3]] integerValue];
    if (!months[month] || day < 1 || day > 31) return nil;
    return [NSString stringWithFormat:@"%04ld-%02ld-%02ld",
            (long)year, (long)months[month].integerValue, (long)day];
}

/* App Store product page: the version-history shelf lives in the
 * serialized-server-data JSON blob. Returns display-version -> exact
 * release date (yyyy-MM-dd) for the ~25 most recent versions, the
 * ordered display versions, and the current externalVersionId. */
static void IRParseProductPage(NSData *data,
                               NSDictionary<NSString *, NSString *> **datesByVersion,
                               NSArray<NSString *> **orderedVersions,
                               NSString **currentExternalID) {
    *datesByVersion = @{};
    *orderedVersions = @[];
    *currentExternalID = nil;
    NSString *html = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!html.length) return;
    NSString *marker = @"id=\"serialized-server-data\">";
    NSRange start = [html rangeOfString:marker];
    if (start.location == NSNotFound) return;
    NSUInteger jsonStart = start.location + start.length;
    NSRange end = [html rangeOfString:@"</script>"
                              options:0
                                range:NSMakeRange(jsonStart, html.length - jsonStart)];
    if (end.location == NSNotFound) return;
    NSString *jsonString = [html substringWithRange:NSMakeRange(jsonStart, end.location - jsonStart)];
    id parsed = [IRHTTP json:[jsonString dataUsingEncoding:NSUTF8StringEncoding] error:nil];
    if (![parsed isKindOfClass:NSDictionary.class]) return;
    NSArray *dataArray = [parsed[@"data"] isKindOfClass:NSArray.class] ? parsed[@"data"] : nil;
    NSDictionary *pageData = nil;
    if (dataArray.count && [dataArray[0] isKindOfClass:NSDictionary.class]) {
        pageData = [dataArray[0][@"data"] isKindOfClass:NSDictionary.class] ? dataArray[0][@"data"] : nil;
    }
    if (!pageData) return;

    id external = pageData[@"externalVersionIdentifier"];
    if ([external isKindOfClass:NSNumber.class] || [external isKindOfClass:NSString.class]) {
        *currentExternalID = [external description];
    }

    NSDictionary *shelfMapping =
        [pageData[@"shelfMapping"] isKindOfClass:NSDictionary.class] ? pageData[@"shelfMapping"] : nil;
    NSDictionary *shelf =
        [shelfMapping[@"mostRecentVersion"] isKindOfClass:NSDictionary.class]
            ? shelfMapping[@"mostRecentVersion"] : nil;
    NSArray *items = nil;
    NSDictionary *seeAll = [shelf[@"seeAllAction"] isKindOfClass:NSDictionary.class] ? shelf[@"seeAllAction"] : nil;
    NSDictionary *seeAllData = [seeAll[@"pageData"] isKindOfClass:NSDictionary.class] ? seeAll[@"pageData"] : nil;
    NSArray *shelves = [seeAllData[@"shelves"] isKindOfClass:NSArray.class] ? seeAllData[@"shelves"] : nil;
    if (shelves.count && [shelves[0] isKindOfClass:NSDictionary.class]) {
        items = [shelves[0][@"items"] isKindOfClass:NSArray.class] ? shelves[0][@"items"] : nil;
    }
    if (!items) {
        items = [shelf[@"items"] isKindOfClass:NSArray.class] ? shelf[@"items"] : nil;
    }
    if (!items) return;

    NSMutableDictionary<NSString *, NSString *> *dates = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *ordered = [NSMutableArray array];
    for (id item in items) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *version = IRBareVersionString(item[@"primarySubtitle"]);
        NSString *date = IRDateString(item[@"secondarySubtitle"]);
        if (!version.length || !date.length) continue;
        if (!dates[version]) [ordered addObject:version];
        dates[version] = date;
    }
    *datesByVersion = dates;
    *orderedVersions = ordered;
}

@implementation IRVersionHistory

+ (void)fetchDisplayVersionsForAppID:(int64_t)appID
                             country:(NSString *)country
                          completion:(void (^)(NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *))completion {
    if (appID <= 0) {
        completion(@{});
        return;
    }
    NSString *cc = country.length ? country.lowercaseString : @"us";
    NSString *cacheKey = [NSString stringWithFormat:@"%lld|%@", (long long)appID, cc];
    @synchronized (IRHistoryCache()) {
        NSDictionary *cached = IRHistoryCache()[cacheKey];
        if (cached) {
            IRLogf(@"version history: cache hit for %lld (%lu versions)",
                   (long long)appID, (unsigned long)cached.count);
            completion(cached);
            return;
        }
    }

    dispatch_group_t group = dispatch_group_create();
    __block NSDictionary<NSString *, NSString *> *bilin = @{};
    __block NSDictionary<NSString *, NSString *> *pageDates = @{};
    __block NSArray<NSString *> *pageVersions = @[];
    __block NSString *currentExternalID = nil;

    dispatch_group_enter(group);
    NSString *historyURL = [NSString stringWithFormat:@"%@/%lld",
                            IRVersionHistoryBaseURL, (long long)appID];
    NSMutableURLRequest *historyRequest = IRHistoryRequest(historyURL);
    [historyRequest setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [IRHTTP send:historyRequest completion:^(IRHTTPResult *result, NSError *error) {
        if (result.status == 200 && result.body.length) {
            bilin = IRParseBilinHistory(result.body);
        } else {
            IRLogf(@"version history: history API failed (HTTP %ld%@)",
                   (long)result.status,
                   error ? [NSString stringWithFormat:@", %@", error.localizedDescription] : @"");
        }
        dispatch_group_leave(group);
    }];

    dispatch_group_enter(group);
    NSString *pageURL = [NSString stringWithFormat:@"%@/%@/app/id%lld",
                         IRProductPageBaseURL, cc, (long long)appID];
    NSMutableURLRequest *pageRequest = IRHistoryRequest(pageURL);
    /* Dates only: never let a slow product page hold up the mapping. */
    pageRequest.timeoutInterval = 6;
    [pageRequest setValue:@"ja-JP,ja;q=0.9,en;q=0.8" forHTTPHeaderField:@"Accept-Language"];
    [IRHTTP send:pageRequest completion:^(IRHTTPResult *result, NSError *error) {
        if (result.status == 200 && result.body.length) {
            NSDictionary<NSString *, NSString *> *dates = nil;
            NSArray<NSString *> *ordered = nil;
            NSString *current = nil;
            IRParseProductPage(result.body, &dates, &ordered, &current);
            pageDates = dates ?: @{};
            pageVersions = ordered ?: @[];
            currentExternalID = current;
        } else {
            IRLogf(@"version history: product page failed (HTTP %ld%@)",
                   (long)result.status,
                   error ? [NSString stringWithFormat:@", %@", error.localizedDescription] : @"");
        }
        dispatch_group_leave(group);
    }];

    dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        /* Exact Apple dates attach by display version only when that
         * string is unambiguous in the history (re-releases can repeat
         * a display version under different external IDs). */
        NSMutableDictionary<NSString *, NSNumber *> *displayCounts = [NSMutableDictionary dictionary];
        for (NSString *display in bilin.allValues) {
            displayCounts[display] = @(displayCounts[display].integerValue + 1);
        }
        NSMutableDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *out =
            [NSMutableDictionary dictionaryWithCapacity:bilin.count + 1];
        [bilin enumerateKeysAndObjectsUsingBlock:^(NSString *externalID, NSString *display, BOOL *stop) {
            NSMutableDictionary<NSString *, NSString *> *entry =
                [NSMutableDictionary dictionaryWithObject:display forKey:@"display"];
            if (displayCounts[display].integerValue == 1 && pageDates[display].length) {
                entry[@"release"] = pageDates[display];
            }
            out[externalID] = [entry copy];
        }];
        /* A just-released version may not be in the history yet; the
         * product page still pairs the current external ID with the
         * newest display version. */
        if (currentExternalID.length && pageVersions.firstObject.length && !out[currentExternalID]) {
            NSMutableDictionary<NSString *, NSString *> *entry =
                [NSMutableDictionary dictionaryWithObject:pageVersions.firstObject forKey:@"display"];
            if (pageDates[pageVersions.firstObject].length) {
                entry[@"release"] = pageDates[pageVersions.firstObject];
            }
            out[currentExternalID] = [entry copy];
        }
        IRLogf(@"version history: %lld bulk mapping %lu versions (history %lu, product page %lu)",
               (long long)appID, (unsigned long)out.count,
               (unsigned long)bilin.count, (unsigned long)pageVersions.count);
        if (out.count) {
            @synchronized (IRHistoryCache()) {
                IRHistoryCache()[cacheKey] = [out copy];
            }
        }
        completion([out copy]);
    });
}

@end

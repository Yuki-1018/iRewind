#import "IRModels.h"

static NSString *IRString(id value) {
    if (!value || value == NSNull.null) return @"";
    if ([value isKindOfClass:NSString.class]) return value;
    return [value description];
}

/* SSAccount's public-to-KVC surface varies by iOS version; probe each key
 * independently so one missing property cannot discard the whole account. */
static NSString *IRProxyString(id proxy, NSArray<NSString *> *keys) {
    for (NSString *key in keys) {
        NSString *value = nil;
        @try {
            value = IRString([proxy valueForKey:key]);
        } @catch (__unused NSException *e) {
            value = nil;
        }
        if (value.length) return value;
    }
    return @"";
}

@implementation IRAccount

+ (instancetype)accountFromStoreProxy:(id)proxy {
    if (!proxy) return nil;
    IRAccount *a = [IRAccount new];
    a.email = IRProxyString(proxy, @[@"accountName", @"username", @"appleId", @"email"]);
    a.dsid = IRProxyString(proxy, @[@"directoryServicesIdentifier", @"dsid", @"DSID", @"dsPersonId"]);
    a.passwordToken = IRProxyString(proxy, @[@"passwordToken", @"token"]);
    a.storeFront = IRProxyString(proxy, @[@"storeFrontIdentifier", @"storeFront", @"storefront"]);
    @try {
        a.active = [[proxy valueForKey:@"isActive"] boolValue];
    } @catch (__unused NSException *e) {
        a.active = NO;
    }
    /* A tokenless device account is still useful for display/diagnostics, but
     * the Store client needs dsid + token; IRActiveAccount() ranks a saved
     * manual account with a token above a tokenless device account. */
    if (a.dsid.length == 0 && a.email.length == 0) return nil;
    return a;
}

@end

@implementation IRAppInfo

+ (instancetype)appFromLookup:(NSDictionary *)json {
    if (![json isKindOfClass:NSDictionary.class]) return nil;
    NSNumber *trackId = json[@"trackId"];
    NSString *bundleID = IRString(json[@"bundleId"]);
    if (!trackId || bundleID.length == 0) return nil;

    IRAppInfo *a = [IRAppInfo new];
    a.adamID = trackId.longLongValue;
    a.bundleID = bundleID;
    a.name = IRString(json[@"trackName"]);
    a.version = IRString(json[@"version"]);
    a.iconURL = IRString(json[@"artworkUrl512"] ?: json[@"artworkUrl100"]);
    a.price = [json[@"price"] doubleValue];
    return a;
}

@end

@implementation IRVersionInfo
@end

@implementation IRDecryptReport

- (instancetype)init {
    self = [super init];
    if (self) {
        _failures = @[];
        _lines = @[];
    }
    return self;
}

@end

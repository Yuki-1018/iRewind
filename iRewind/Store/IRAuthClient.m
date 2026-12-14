#import "IRAuthClient.h"
#import "IRDevice.h"
#import "IREndpoints.h"
#import "IRGoBridge.h"
#import "IRHTTP.h"
#import "IRLog.h"
#import "IRLocalize.h"

#import <Security/Security.h>
#import <dlfcn.h>

static NSString *const IRAuthDefaultsKey = @"IRManualAccount";
static NSString *const IRAuthKeychainService = @"com.yuki1018.irewind.account";

static NSError *IRAuthError(IRAuthErrorCode code, NSString *message) {
    return [NSError errorWithDomain:@"com.yuki1018.irewind.auth" code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"auth error"}];
}

static BOOL IRKeychainSet(NSString *value) {
    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: IRAuthKeychainService,
        (__bridge id)kSecAttrAccount: @"passwordToken",
    };
    NSMutableDictionary *add = [query mutableCopy];
    add[(__bridge id)kSecValueData] = data;
    OSStatus st = SecItemAdd((__bridge CFDictionaryRef)add, NULL);
    if (st == errSecDuplicateItem) {
        NSDictionary *update = @{(__bridge id)kSecValueData: data};
        st = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)update);
    }
    return st == errSecSuccess;
}

static NSString *_Nullable IRKeychainGet(void) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: IRAuthKeychainService,
        (__bridge id)kSecAttrAccount: @"passwordToken",
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (st != errSecSuccess || !result) return nil;
    NSData *data = (__bridge_transfer NSData *)result;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static void IRKeychainDelete(void) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: IRAuthKeychainService,
        (__bridge id)kSecAttrAccount: @"passwordToken",
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
}

/* Generic per-account Keychain items (saved credentials email/password). */
static BOOL IRKeychainSetForAccount(NSString *value, NSString *account) {
    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: IRAuthKeychainService,
        (__bridge id)kSecAttrAccount: account,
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
        st = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)update);
    }
    return st == errSecSuccess;
}

static NSString *_Nullable IRKeychainGetForAccount(NSString *account) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: IRAuthKeychainService,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (st != errSecSuccess || !result) return nil;
    NSData *data = (__bridge_transfer NSData *)result;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static void IRKeychainDeleteForAccount(NSString *account) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: IRAuthKeychainService,
        (__bridge id)kSecAttrAccount: account,
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
}

/* In-memory cache for the saved account. savedAccount is called from the
 * main thread during cell rendering (Settings account/sign-out rows,
 * numberOfRows, Home) on every layout pass AND once per second via the
 * sign-in tick during a multi-minute Go login. Reading NSUserDefaults +
 * the Keychain (securityd IPC) on every such call is exactly the kind of
 * main-thread stall that ends in a Watchdog kill (0x8BADF00D) — so the
 * persisted account is loaded once (warmed off-main at launch), then
 * served as a cheap clone. save/clear refresh the cache. The lock is
 * held only for the first load (one Keychain read) and for clone swaps. */
static IRAccount *_IRCachedSavedAccount;
static BOOL _IRsavedAccountLoaded;
static NSDictionary<NSString *, NSString *> *_IRCachedCredentials;
static BOOL _IRcredentialsLoaded;

static id IRSavedAccountLock(void) {
    static id lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

static IRAccount *_Nullable IRCloneAccount(IRAccount *_Nullable a) {
    if (!a) return nil;
    IRAccount *c = [IRAccount new];
    c.email = a.email;
    c.dsid = a.dsid;
    c.passwordToken = a.passwordToken;
    c.storeFront = a.storeFront;
    c.active = a.active;
    return c;
}

static IRAccount *_Nullable IRLoadSavedAccountFromDisk(void) {
    NSDictionary *saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:IRAuthDefaultsKey];
    NSString *token = IRKeychainGet();
    if (![saved isKindOfClass:NSDictionary.class] || token.length == 0) return nil;
    IRAccount *a = [IRAccount new];
    a.email = saved[@"email"] ?: @"";
    a.dsid = saved[@"dsid"] ?: @"";
    a.storeFront = saved[@"storeFront"] ?: @"";
    a.passwordToken = token;
    a.active = YES;
    if (a.dsid.length == 0) return nil;
    return a;
}

@implementation IRAuthClient

+ (nullable IRAccount *)savedAccount {
    @synchronized (IRSavedAccountLock()) {
        if (!_IRsavedAccountLoaded) {
            _IRCachedSavedAccount = IRLoadSavedAccountFromDisk();
            _IRsavedAccountLoaded = YES;
        }
        return IRCloneAccount(_IRCachedSavedAccount);
    }
}

+ (void)saveAccount:(IRAccount *)account {
    if (!account) return;
    [NSUserDefaults.standardUserDefaults setObject:@{
        @"email": account.email ?: @"",
        @"dsid": account.dsid ?: @"",
        @"storeFront": account.storeFront ?: @"",
    } forKey:IRAuthDefaultsKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    IRKeychainSet(account.passwordToken ?: @"");
    @synchronized (IRSavedAccountLock()) {
        _IRCachedSavedAccount = (account.passwordToken.length && account.dsid.length)
            ? IRCloneAccount(account) : nil;
        _IRsavedAccountLoaded = YES;
    }
}

+ (void)clearSavedAccount {
    /* Sign-out: session token/DSID + Go state go away. The saved
     * credentials (email/password) intentionally stay for prefill. */
    [NSUserDefaults.standardUserDefaults removeObjectForKey:IRAuthDefaultsKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    IRKeychainDelete();
    [IRGoBridge clearSession];
    @synchronized (IRSavedAccountLock()) {
        _IRCachedSavedAccount = nil;
        _IRsavedAccountLoaded = YES;
    }
}

+ (NSDictionary<NSString *, NSString *> *)savedCredentials {
    @synchronized (IRSavedAccountLock()) {
        if (!_IRcredentialsLoaded) {
            NSMutableDictionary *out = [NSMutableDictionary dictionary];
            NSString *email = IRKeychainGetForAccount(@"savedEmail");
            NSString *password = IRKeychainGetForAccount(@"savedPassword");
            if (email.length) out[@"email"] = email;
            if (password.length) out[@"password"] = password;
            _IRCachedCredentials = [out copy];
            _IRcredentialsLoaded = YES;
        }
        return [_IRCachedCredentials copy] ?: @{};
    }
}

+ (void)saveCredentialsEmail:(NSString *)email password:(NSString *)password {
    if (email.length) IRKeychainSetForAccount(email, @"savedEmail");
    if (password.length) IRKeychainSetForAccount(password, @"savedPassword");
    @synchronized (IRSavedAccountLock()) {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        if (email.length) out[@"email"] = email;
        else if (_IRCachedCredentials[@"email"]) out[@"email"] = _IRCachedCredentials[@"email"];
        if (password.length) out[@"password"] = password;
        else if (_IRCachedCredentials[@"password"]) out[@"password"] = _IRCachedCredentials[@"password"];
        _IRCachedCredentials = [out copy];
        _IRcredentialsLoaded = YES;
    }
}

+ (void)clearSavedCredentials {
    IRKeychainDeleteForAccount(@"savedEmail");
    IRKeychainDeleteForAccount(@"savedPassword");
    @synchronized (IRSavedAccountLock()) {
        _IRCachedCredentials = @{};
        _IRcredentialsLoaded = YES;
    }
}

+ (NSDictionary<NSString *, NSString *> *)anisetteHeaders {
    static NSDictionary *cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        dlopen("/System/Library/PrivateFrameworks/AOSKit.framework/AOSKit", RTLD_LAZY);
        NSArray<NSString *> *classNames = @[@"AOSUtilities", @"AOSAccountManagement"];
        NSArray<NSString *> *selectors = @[
            @"generateAnisetteData", @"anisetteData", @"generateAnisetteHeaders",
            @"anisetteHeaders", @"deviceAnisetteData", @"fetchAnisetteData",
        ];
        for (NSString *name in classNames) {
            Class cls = NSClassFromString(name);
            if (!cls) continue;
            for (NSString *selName in selectors) {
                SEL sel = NSSelectorFromString(selName);
                id result = nil;
                @try {
                    if ([cls respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                        result = [cls performSelector:sel];
#pragma clang diagnostic pop
                    } else {
                        /* Try a shared/default instance. */
                        SEL sharedSel = NSSelectorFromString(@"sharedUtilities");
                        if (![cls respondsToSelector:sharedSel]) sharedSel = NSSelectorFromString(@"sharedInstance");
                        if ([cls respondsToSelector:sharedSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                            id inst = [cls performSelector:sharedSel];
                            if (inst && [inst respondsToSelector:sel]) result = [inst performSelector:sel];
#pragma clang diagnostic pop
                        }
                    }
                } @catch (__unused NSException *e) {
                    result = nil;
                }
                if ([result isKindOfClass:NSDictionary.class]) {
                    for (id k in result) {
                        id v = result[k];
                        if ([k isKindOfClass:NSString.class] && [v isKindOfClass:NSString.class]) out[k] = v;
                        else if ([k isKindOfClass:NSString.class] && v) out[k] = [v description];
                    }
                    if (out.count) break;
                }
            }
            if (out.count) break;
        }
        /* Rename the on-device MD keys to the Store's AMD header names when present. */
        NSMutableDictionary *renamed = [NSMutableDictionary dictionary];
        for (NSString *k in out) {
            NSString *key = k;
            if ([k isEqualToString:@"X-Apple-I-MD"]) key = @"X-Apple-AMD";
            else if ([k isEqualToString:@"X-Apple-I-MD-M"]) key = @"X-Apple-AMD-M";
            renamed[key] = out[k];
        }
        IRLogf(@"anisette: %lu header(s) from AOSKit", (unsigned long)renamed.count);
        cached = renamed;
    });
    return cached ?: @{};
}

+ (void)loginWithEmail:(NSString *)email
              password:(NSString *)password
              authCode:(NSString *)authCode
            completion:(void (^)(IRAccount *, NSError *))completion {
    /* Persist credentials up front (Keychain) so a 2FA retry, an app
     * restart mid-flow, or the next sign-in never needs retyping. The
     * one-time auth code is deliberately NOT saved. */
    if (email.length && password.length) {
        [self saveCredentialsEmail:email password:password];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        /* Preferred path: embedded ipatool engine (modern bag/anisette/AMD/SAP
         * protocol). Falls back to the hand-written MZFinance login below only
         * when the Go bridge is not linked or fails for a non-2FA reason.
         * A 2FA demand is surfaced immediately so the user can re-enter with
         * the code instead of burning a second login attempt. */
        /* No client-side timeout here, deliberately: the vendored engine's
         * nativeLogin first downloads Apple runtime assets via IPSW byte
         * ranges, provisions an anisette identity under Unicorn, answers
         * RP/SP AMD challenges, and only then reaches the authenticate call
         * that triggers Apple's 2FA code. On a first run that legitimately
         * takes several minutes; cutting it off (an earlier 240 s race)
         * guaranteed the code could never arrive. Engine progress goes to
         * the app log (Settings → Log); the user can always cancel in the
         * UI (generation guard there); every network/emulation step inside
         * the engine has its own bounded timeout. */
        if ([IRGoBridge isAvailable]) {
            IRLogf(@"auth: go bridge login start for %@ (authCode=%@)", email ?: @"",
                   authCode.length ? @"present" : @"none");
            NSError *goError = nil;
            IRAccount *goAccount = [IRGoBridge loginWithEmail:email password:password authCode:authCode error:&goError];
            IRLogf(@"auth: go bridge login returned account=%@ error=%@", goAccount.email ?: @"(none)", goError.localizedDescription ?: @"(none)");
            if (goAccount) {
                [self saveAccount:goAccount];
                dispatch_async(dispatch_get_main_queue(), ^{ completion(goAccount, nil); });
                return;
            }
            if (goError && goError.code == IRAuthErrorNeedsAuthCode) {
                /* Apple is demanding a 2FA code: surface that immediately
                 * (localized) instead of falling back and burning attempts. */
                NSError *mapped = IRAuthError(IRAuthErrorNeedsAuthCode, IRLocalized(@"auth.needsAuthCode"));
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, mapped); });
                return;
            }
            IRLogf(@"auth: go bridge login failed (%@); falling back to MZFinance login", goError.localizedDescription ?: @"unknown");
        }
        IRAccount *account = nil;
        NSError *error = nil;
        for (NSInteger attempt = 1; attempt <= 2 && !account; attempt++) {
            account = [self loginAttempt:email password:password authCode:authCode
                                  attempt:attempt error:&error];
            if (!account && error && error.code == IRAuthErrorBadCredentials && attempt == 1 && authCode.length == 0) {
                /* ipatool retries once with attempt=2 before surfacing 2FA. */
                continue;
            }
            break;
        }
        if (account) [self saveAccount:account];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(account, error); });
    });
}

+ (nullable IRAccount *)loginAttempt:(NSString *)email
                            password:(NSString *)password
                            authCode:(NSString *)authCode
                             attempt:(NSInteger)attempt
                               error:(NSError **)error {
    NSString *guid = [IRDevice guid];
    NSString *url = [NSString stringWithFormat:@"https://%@%@?guid=%@",
                     IRPrivateStoreHost, IRAuthenticatePath, guid];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/x-apple-plist" forHTTPHeaderField:@"Content-Type"];
    [request setValue:IRStoreUserAgent forHTTPHeaderField:@"User-Agent"];
    for (NSString *k in [self anisetteHeaders]) {
        [request setValue:self.anisetteHeaders[k] forHTTPHeaderField:k];
    }

    NSString *code = [[authCode stringByReplacingOccurrencesOfString:@" " withString:@""] stringByTrimmingCharactersInSet:
                      NSCharacterSet.whitespaceCharacterSet];
    NSDictionary *body = @{
        @"appleId": email ?: @"",
        @"attempt": [@(attempt) stringValue],
        @"guid": guid,
        @"password": [NSString stringWithFormat:@"%@%@", password ?: @"", code],
        @"rmp": @"0",
        @"why": @"signIn",
    };
    NSError *plistError = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:body
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:&plistError];
    if (!data) { if (error) *error = plistError; return nil; }
    request.HTTPBody = data;

    IRHTTPResult *r = [IRHTTP sendSync:request error:error];
    if (!r) return nil;

    /* SAP / AMD challenge: Apple wants a signed action we cannot forge here. */
    NSString *amdAction = nil;
    NSString *dsidHeader = nil;
    NSString *storeFrontHeader = nil;
    NSString *setCookie = nil;
    for (NSString *k in r.headers) {
        if ([k caseInsensitiveCompare:@"X-Apple-AMD-Action"] == NSOrderedSame) amdAction = r.headers[k];
        else if ([k caseInsensitiveCompare:@"X-Dsid"] == NSOrderedSame) dsidHeader = r.headers[k];
        else if ([k caseInsensitiveCompare:@"X-Set-Apple-Store-Front"] == NSOrderedSame) storeFrontHeader = r.headers[k];
        else if ([k caseInsensitiveCompare:@"Set-Cookie"] == NSOrderedSame) setCookie = r.headers[k];
    }
    if (amdAction.length) {
        if (error) *error = IRAuthError(IRAuthErrorSAPRequired,
            [NSString stringWithFormat:@"%@ (X-Apple-AMD-Action: %@)", IRLocalized(@"auth.sapRequired"), amdAction]);
        IRLogf(@"auth: SAP challenge action=%@", amdAction);
        return nil;
    }

    id plist = [IRHTTP propertyList:r.body error:nil];
    if (![plist isKindOfClass:NSDictionary.class]) {
        if (error) *error = IRAuthError(IRAuthErrorMalformed,
            [NSString stringWithFormat:@"HTTP %ld, non-plist response", (long)r.status]);
        return nil;
    }
    NSDictionary *resp = plist;
    NSString *failure = [resp[@"failureType"] description];
    NSString *message = [resp[@"customerMessage"] description];
    if (message == (id)NSNull.null) message = nil;

    if ([message isEqualToString:@"MZFinance.BadLogin.Configurator_message"]) {
        if (error) *error = IRAuthError(IRAuthErrorNeedsAuthCode, IRLocalized(@"auth.needsAuthCode"));
        return nil;
    }
    if ([failure isEqualToString:@"-5000"]) {
        if (error) *error = IRAuthError(IRAuthErrorBadCredentials, IRLocalized(@"auth.badCredentials"));
        return nil;
    }
    if (failure.length && ![failure isEqualToString:@"(null)"]) {
        if (error) *error = IRAuthError(IRAuthErrorServer,
            message.length ? message : [NSString stringWithFormat:@"Store error %@", failure]);
        return nil;
    }

    NSString *token = resp[@"passwordToken"];
    NSString *dsid = resp[@"dsPersonId"];
    if (dsid.length == 0) dsid = dsidHeader;
    if (dsid.length == 0 && setCookie.length) {
        /* mz_at=12345 / mz_at_ssl-12345 style cookies carry the DSID. */
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"mz_at(?:0|_ssl)-([0-9]+)"
                                                                            options:0 error:nil];
        NSTextCheckingResult *m = [re firstMatchInString:setCookie options:0 range:NSMakeRange(0, setCookie.length)];
        if (m && [m rangeAtIndex:1].location != NSNotFound) {
            dsid = [setCookie substringWithRange:[m rangeAtIndex:1]];
        }
    }
    if (token.length == 0 || dsid.length == 0) {
        if (error) *error = IRAuthError(IRAuthErrorMalformed, IRLocalized(@"auth.malformed"));
        return nil;
    }

    NSDictionary *accountInfo = resp[@"accountInfo"];
    NSString *sf = storeFrontHeader.length ? storeFrontHeader : @"";

    IRAccount *a = [IRAccount new];
    a.email = accountInfo[@"appleId"] ?: email ?: @"";
    a.dsid = dsid;
    a.passwordToken = token;
    a.storeFront = [IRDevice normalizedStoreFront:sf];
    IRLogf(@"auth: signed in %@ dsid=%@ storefront=%@", a.email, a.dsid, a.storeFront);
    return a;
}

@end

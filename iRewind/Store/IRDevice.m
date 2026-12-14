#import "IRDevice.h"
#import "IREndpoints.h"
#import "IRLog.h"

#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <UIKit/UIKit.h>

typedef CFStringRef (*MGCopyAnswerFn)(CFStringRef);

@implementation IRDevice

+ (NSString *)guid {
    static NSString *guid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *wifi = nil;
        void *mg = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_LAZY);
        if (mg) {
            MGCopyAnswerFn copy = (MGCopyAnswerFn)dlsym(mg, "MGCopyAnswer");
            if (copy) {
                CFStringRef value = copy(CFSTR("WiFiAddress"));
                if (value) {
                    wifi = CFBridgingRelease(value);
                }
            }
        }

        NSString *hex = [[wifi uppercaseString] stringByReplacingOccurrencesOfString:@":" withString:@""];
        if (hex.length >= 12 && ![hex isEqualToString:@"020000000000"]) {
            guid = [hex substringToIndex:12];
            return;
        }

        NSString *uuid = UIDevice.currentDevice.identifierForVendor.UUIDString;
        hex = [[uuid stringByReplacingOccurrencesOfString:@"-" withString:@""] uppercaseString];
        if (hex.length >= 12) {
            guid = [hex substringToIndex:12];
        } else {
            guid = @"020000000000";
        }
    });
    return guid;
}

+ (NSArray<IRAccount *> *)storeAccounts {
    static NSArray<IRAccount *> *cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *out = [NSMutableArray array];
        dlopen("/System/Library/PrivateFrameworks/StoreServices.framework/StoreServices", RTLD_LAZY);
        Class storeClass = NSClassFromString(@"SSAccountStore");
        if (!storeClass) {
            IRLogf(@"StoreServices: SSAccountStore not loadable");
            cached = @[];
            return;
        }

        id store = nil;
        @try {
            SEL sel = NSSelectorFromString(@"defaultStore");
            if ([storeClass respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                store = [storeClass performSelector:sel];
#pragma clang diagnostic pop
            }
        } @catch (NSException *e) {
            IRLogf(@"SSAccountStore.defaultStore: %@", e.reason);
        }
        if (!store) {
            cached = @[];
            return;
        }

        NSArray *proxies = nil;
        @try {
            proxies = [store valueForKey:@"accounts"];
        } @catch (NSException *e) {
            IRLogf(@"SSAccountStore.accounts: %@", e.reason);
        }

        if (![proxies isKindOfClass:NSArray.class] || proxies.count == 0) {
            @try {
                id active = [store valueForKey:@"activeAccount"];
                if (active) proxies = @[active];
            } @catch (__unused NSException *e) {
            }
        }

        for (id proxy in proxies) {
            IRAccount *a = [IRAccount accountFromStoreProxy:proxy];
            if (a) [out addObject:a];
        }
        IRLogf(@"StoreServices: %lu usable account(s)", (unsigned long)out.count);
        cached = out;
    });
    return cached;
}

+ (IRAccount *)activeAccount {
    NSArray<IRAccount *> *accounts = [self storeAccounts];
    for (IRAccount *a in accounts) {
        if (a.active) return a;
    }
    return accounts.firstObject;
}

+ (NSString *)normalizedStoreFront:(NSString *)storeFront {
    NSString *sf = [storeFront stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (sf.length == 0) return IRDefaultStoreFront;
    if ([sf containsString:@"-"]) return sf;

    NSCharacterSet *nonDigits = NSCharacterSet.decimalDigitCharacterSet.invertedSet;
    if ([sf rangeOfCharacterFromSet:nonDigits].location == NSNotFound) {
        return [sf stringByAppendingString:@"-1,29"];
    }
    return IRDefaultStoreFront;
}

+ (NSString *)countryCode {
    NSString *cc = [NSLocale.currentLocale objectForKey:NSLocaleCountryCode];
    if (!cc.length) cc = NSLocale.preferredLanguages.firstObject;
    if (cc.length >= 2) return [[cc substringToIndex:2] lowercaseString];
    return @"us";
}

@end

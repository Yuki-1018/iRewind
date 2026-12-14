#import "IRInstaller.h"
#import "IRArchive.h"
#import "IRLog.h"
#import "IRManifestServer.h"
#import "IRPaths.h"
#import "IREndpoints.h"
#import "IRHTTP.h"

#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <UIKit/UIKit.h>

static IRManifestServer *gServer;
static dispatch_source_t gServerTimer;
static UIBackgroundTaskIdentifier gOTABackgroundTask = 0; /* UIBackgroundTaskInvalid */

@interface IRInstaller ()
+ (IRInstallReport *)trySPIInstall:(NSString *)ipaPath
                         bundleID:(NSString *)bundleID
                            title:(NSString *)title
                          version:(NSString *)version
                          logLines:(NSMutableArray<NSString *> *)logLines;
+ (IRInstallReport *)tryOTAInstall:(NSString *)ipaPath
                          bundleID:(NSString *)bundleID
                             title:(NSString *)title
                           version:(NSString *)version
                          logLines:(NSMutableArray<NSString *> *)logLines;
+ (void)scheduleServerStop;
@end

/* Strict RFC3986-unreserved percent-encoding (alphanumerics + -_.~ only).
 * Used for every query value and for the itms-services url= parameter, so
 * separators can never leak into the wrong level of URL parsing. */
static NSString *IRStrictPercentEncode(NSString *value) {
    static NSCharacterSet *allowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *set = [NSCharacterSet.alphanumericCharacterSet mutableCopy];
        [set addCharactersInString:@"-_.~"];
        allowed = [set copy];
    });
    return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

/* api.palera.in/genPlist (the semi-local OTA pattern Feather/ForgeSign use):
 * a stateless GET that returns a manifest plist over trusted HTTPS whose
 * software-package URL is the fetchurl we supply (our loopback package).
 * Verified live: HTTP 200 + plist naming our bundleID and package URL.
 * Sent to the service: bundleID/title/version + loopback URL only. */
static NSString *IRPaleraManifestURL(NSString *bundleID, NSString *title,
                                     NSString *version, NSString *fetchURL) {
    if (!bundleID.length || !fetchURL.length) return nil;
    NSString *name = title.length ? title : bundleID;
    return [NSString stringWithFormat:@"%@?bundleid=%@&name=%@&version=%@&fetchurl=%@",
            IRPaleraPlistBaseURL,
            IRStrictPercentEncode(bundleID),
            IRStrictPercentEncode(name),
            IRStrictPercentEncode(version ?: @""),
            IRStrictPercentEncode(fetchURL)];
}

/* Fetch the generated manifest once, here, so a dead/unreachable service
 * fails loudly in the log instead of surfacing as a silent system-side
 * "Unable to Install" later. Caller is on a background queue. */
static BOOL IRProbePaleraManifest(NSString *urlString, NSString *bundleID,
                                  NSMutableArray<NSString *> *logLines) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return NO;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 20;
    NSError *error = nil;
    IRHTTPResult *result = [IRHTTP sendSync:request error:&error];
    NSString *body = result.body
        ? [[NSString alloc] initWithData:result.body encoding:NSUTF8StringEncoding] : nil;
    BOOL ok = result && result.status == 200 && body.length
        && [body containsString:@"<plist"]
        && [body containsString:@"software-package"]
        && [body containsString:bundleID];
    [logLines addObject:[NSString stringWithFormat:@"OTA: palera genPlist probe -> HTTP %ld%@",
                         (long)(result ? result.status : 0),
                         ok ? @" OK (manifest names this bundle + loopback package)"
                            : [NSString stringWithFormat:@" FAILED (%@)",
                               error.localizedDescription ?: @"unexpected response"]]];
    return ok;
}

@implementation IRInstaller

+ (void)installIPAAtPath:(NSString *)ipaPath completion:(IRInstallCompletion)completion {
    NSDictionary *info = [self ipaInfoAtPath:ipaPath];
    [self installIPAAtPath:ipaPath
                  bundleID:info[@"bundleID"]
                     title:info[@"title"]
                   version:info[@"version"]
                completion:completion];
}

+ (void)installIPAAtPath:(NSString *)ipaPath
                bundleID:(NSString *)bundleID
                   title:(NSString *)title
                 version:(NSString *)version
              completion:(IRInstallCompletion)completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray<NSString *> *logLines = [NSMutableArray array];
        NSString *bid = bundleID.length ? bundleID : @"";
        NSString *ttl = title.length ? title : ipaPath.lastPathComponent;
        NSString *ver = version.length ? version : @"";

        IRInstallReport *report = [self trySPIInstall:ipaPath
                                             bundleID:bid
                                                title:ttl
                                              version:ver
                                             logLines:logLines];
        if (!report.installed) {
            report.errorMessage = [report.errorMessage stringByAppendingString:
                [NSString stringWithFormat:@"\n%@", @"SPI install failed; trying OTA."]];
            IRInstallReport *ota = [self tryOTAInstall:ipaPath
                                              bundleID:bid
                                                 title:ttl
                                               version:ver
                                              logLines:logLines];
            if (ota.launched) {
                /* OTA handoff succeeded. The SPI failure is expected on
                 * stock iOS (no install entitlement) and is already in
                 * logLines; do NOT carry it over as this report's error,
                 * or the UI presents a successful OTA install as an error
                 * (the install completion alert appends errorMessage). */
                ota.errorMessage = nil;
                report = ota;
            } else if (ota.errorMessage.length) {
                report.errorMessage = [NSString stringWithFormat:@"%@\n%@", report.errorMessage ?: @"", ota.errorMessage];
                report.logLines = logLines;
            }
        }

        report.logLines = logLines;
        IRLogf(@"install %@ %@ -> method=%@ launched=%d installed=%d error=%@",
               bid, ver, report.method, report.launched, report.installed, report.errorMessage ?: @"-");
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(report);
        });
    });
}

+ (IRInstallReport *)trySPIInstall:(NSString *)ipaPath
                         bundleID:(NSString *)bundleID
                            title:(NSString *)title
                          version:(NSString *)version
                         logLines:(NSMutableArray<NSString *> *)logLines {
    IRInstallReport *report = [IRInstallReport new];
    report.bundleID = bundleID;
    report.title = title;
    report.version = version;
    report.outputPath = ipaPath;

    dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_LAZY);
    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!wsClass) {
        report.errorMessage = @"LSApplicationWorkspace unavailable";
        [logLines addObject:@"SPI: LSApplicationWorkspace not loadable"];
        return report;
    }

    id workspace = nil;
    @try {
        SEL sel = NSSelectorFromString(@"defaultWorkspace");
        if ([wsClass respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            workspace = [wsClass performSelector:sel];
#pragma clang diagnostic pop
        }
    } @catch (NSException *e) {
        report.errorMessage = e.reason;
        return report;
    }
    if (!workspace) {
        report.errorMessage = @"LSApplicationWorkspace.defaultWorkspace returned nil";
        return report;
    }

    /* Try the known install selector spellings in order; when none
     * match, log every install* selector this iOS implements so a
     * future iOS change is diagnosable from the log alone. */
    NSArray<NSString *> *candidates = @[
        @"installApplication:withOptions:error:",
        @"installApplication:withOptions:",
        @"installApplication:options:error:",
    ];
    SEL installSel = NULL;
    for (NSString *name in candidates) {
        SEL sel = NSSelectorFromString(name);
        if ([workspace respondsToSelector:sel]) { installSel = sel; break; }
    }
    if (!installSel) {
        NSMutableArray<NSString *> *available = [NSMutableArray array];
        unsigned int count = 0;
        Method *methods = class_copyMethodList(wsClass, &count);
        for (unsigned int i = 0; i < count; i++) {
            NSString *name = NSStringFromSelector(method_getName(methods[i]));
            if ([name hasPrefix:@"install"]) [available addObject:name];
        }
        if (methods) free(methods);
        report.errorMessage = @"no installApplication SPI selector on this iOS";
        [logLines addObject:[NSString stringWithFormat:
            @"SPI: selector missing (available install selectors: %@)",
            available.count ? [available componentsJoinedByString:@", "] : @"(none)"]];
        return report;
    }

    /* LSApplicationWorkspace consumes (moves/deletes) the package it is
     * given — appinst and TrollStore both hand it a throwaway copy for
     * exactly this reason. Never pass the user's IPA itself, and give
     * every attempt a fresh copy. Attempts (in order):
     *   1. @{CFBundleIdentifier: <bid>}  (appinst/TrollStore shape)
     *   2. @{}                           (empty options)
     * Each attempt is logged with its selector/options/result. On a
     * stock device a sandboxed app has no install entitlement and every
     * attempt answers OSStatus -4 (unimp/denied) — logged verbatim. */
    BOOL hasErrorParam = [NSStringFromSelector(installSel) hasSuffix:@":error:"];
    NSMutableArray<NSDictionary *> *optionSets = [NSMutableArray array];
    if (bundleID.length) [optionSets addObject:@{@"CFBundleIdentifier": bundleID}];
    [optionSets addObject:@{}];

    BOOL ok = NO;
    NSError *lastError = nil;
    NSUInteger attemptNo = 0;
    for (NSDictionary *options in optionSets) {
        attemptNo++;
        NSString *tempCopy = [NSTemporaryDirectory() stringByAppendingPathComponent:
                              [NSString stringWithFormat:@"irewind-install-%@.ipa", NSUUID.UUID.UUIDString]];
        BOOL copied = [NSFileManager.defaultManager copyItemAtPath:ipaPath toPath:tempCopy error:nil];
        NSString *installPath = copied ? tempCopy : ipaPath;
        if (!copied) {
            [logLines addObject:@"SPI: temp copy failed; passing original IPA (it may be consumed)"];
        }
        NSURL *url = [NSURL fileURLWithPath:installPath];

        NSError *error = nil;
        BOOL attemptOK = NO;
        @try {
            if (hasErrorParam) {
                typedef BOOL (*IRInstallFn)(id, SEL, NSURL *, NSDictionary *, NSError **);
                IRInstallFn fn = (IRInstallFn)objc_msgSend;
                attemptOK = fn(workspace, installSel, url, options, &error);
            } else {
                typedef BOOL (*IRInstallFn2)(id, SEL, NSURL *, NSDictionary *);
                IRInstallFn2 fn = (IRInstallFn2)objc_msgSend;
                attemptOK = fn(workspace, installSel, url, options);
            }
        } @catch (NSException *e) {
            error = [NSError errorWithDomain:@"com.yuki1018.irewind.install" code:1
                                    userInfo:@{NSLocalizedDescriptionKey: e.reason ?: @"SPI exception"}];
        }
        if (copied) [NSFileManager.defaultManager removeItemAtPath:tempCopy error:nil];
        lastError = error;

        NSString *outcome = attemptOK ? @"succeeded"
            : error ? [NSString stringWithFormat:@"failed (%@ domain=%@ code=%ld)",
                       error.localizedDescription, error.domain, (long)error.code]
                    : @"failed (returned NO, no error)";
        [logLines addObject:[NSString stringWithFormat:@"SPI attempt %lu (%@ options=%@) -> %@",
                             (unsigned long)attemptNo, NSStringFromSelector(installSel),
                             options.count ? options : @"{}", outcome]];
        if (attemptOK) { ok = YES; break; }
    }

    report.method = @"spi";
    report.launched = NO;
    if (ok) {
        report.installed = YES;
        report.launched = YES;
        [logLines addObject:[NSString stringWithFormat:@"SPI: %@ succeeded", NSStringFromSelector(installSel)]];
    } else {
        NSString *detail = lastError
            ? [NSString stringWithFormat:@"%@ (domain=%@ code=%ld)",
                                       lastError.localizedDescription, lastError.domain, (long)lastError.code]
            : @"SPI install returned NO without an error";
        report.errorMessage = [NSString stringWithFormat:@"%@ via %@ (%lu attempts)",
                               detail, NSStringFromSelector(installSel), (unsigned long)attemptNo];
        [logLines addObject:[NSString stringWithFormat:@"SPI failed: %@", report.errorMessage]];
        if (lastError && lastError.code == -4) {
            [logLines addObject:@"SPI: OSStatus -4 = unimplemented/denied — a sandboxed sideloaded app has no install entitlement on stock iOS; SPI install can only succeed on privileged (TrollStore/jailbreak) setups. Reliable route: install with your own signing tool."];
        }
    }
    return report;
}

+ (IRInstallReport *)tryOTAInstall:(NSString *)ipaPath
                          bundleID:(NSString *)bundleID
                             title:(NSString *)title
                           version:(NSString *)version
                         logLines:(NSMutableArray<NSString *> *)logLines {
    IRInstallReport *report = [IRInstallReport new];
    report.bundleID = bundleID;
    report.title = title;
    report.version = version;
    report.outputPath = ipaPath;

    if (![NSFileManager.defaultManager fileExistsAtPath:ipaPath]) {
        report.errorMessage = @"IPA not found";
        return report;
    }

    @synchronized (self) {
        [gServer stop];
        gServer = nil;
        IRManifestServer *server = [[IRManifestServer alloc] initWithIPAPath:ipaPath
                                                                  bundleID:bundleID
                                                                     title:title
                                                                   version:version];
        NSError *error = nil;
        if (![server start:&error]) {
            report.errorMessage = error.localizedDescription ?: @"manifest server failed to start";
            return report;
        }
        gServer = server;
        server.onPackageServed = ^{
            /* The system fetched the whole IPA: restart the stop window
             * so a slow installd verification keeps the server alive. */
            [IRInstaller scheduleServerStop];
        };
        [self scheduleServerStop];

        /* iOS fetches the manifest over trusted HTTPS only, so the loopback
         * HTTP manifest cannot be the primary path on stock iOS. Generate
         * the manifest via api.palera.in/genPlist (HTTPS, stateless) pointing
         * at our loopback package URL; fall back to the local HTTP manifest
         * only when the service is unusable (older/privileged setups). */
        NSString *manifest = IRPaleraManifestURL(bundleID, title, version, server.packageURLString);
        BOOL viaPalera = NO;
        if (manifest.length) {
            if (IRProbePaleraManifest(manifest, bundleID, logLines)) {
                viaPalera = YES;
            } else {
                [logLines addObject:@"OTA: palera manifest unusable; falling back to loopback HTTP manifest (iOS usually rejects it without fetching)"];
                manifest = server.manifestURLString;
            }
        } else {
            [logLines addObject:@"OTA: no bundleID/package URL for palera genPlist; using loopback HTTP manifest"];
            manifest = server.manifestURLString;
        }
        NSString *encoded = IRStrictPercentEncode(manifest);
        NSString *urlString = [NSString stringWithFormat:@"itms-services://?action=download-manifest&url=%@", encoded];
        NSURL *url = [NSURL URLWithString:urlString];
        __block BOOL opened = NO;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_main_queue(), ^{
            /* Keep this process alive after openURL switches to the
             * system install prompt: SpringBoard/installd fetch the
             * manifest + IPA from our loopback server, and a suspended
             * app serves nothing. The task is ended when the server
             * stops (scheduleServerStop). */
            if (gOTABackgroundTask == UIBackgroundTaskInvalid) {
                gOTABackgroundTask = [UIApplication.sharedApplication
                    beginBackgroundTaskWithName:@"com.yuki1018.irewind.ota"
                              expirationHandler:^{
                                  IRLogf(@"install: OTA background task expired; ending it");
                                  if (gOTABackgroundTask != UIBackgroundTaskInvalid) {
                                      [UIApplication.sharedApplication endBackgroundTask:gOTABackgroundTask];
                                      gOTABackgroundTask = UIBackgroundTaskInvalid;
                                  }
                              }];
            }
            [UIApplication.sharedApplication openURL:url options:@{}
                                   completionHandler:^(BOOL success) {
                                       opened = success;
                                       dispatch_semaphore_signal(sem);
                                   }];
        });
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

        report.method = @"ota";
        report.launched = opened;
        if (opened) {
            [logLines addObject:[NSString stringWithFormat:@"OTA: handed %@ to itms-services", manifest]];
            if (viaPalera) {
                [logLines addObject:@"OTA: iOS fetches the manifest over HTTPS from api.palera.in, then downloads the package from our loopback server — watch for manifest-server GET /package.ipa lines below. (Sent to the service: bundleID/title/version + loopback package URL only; the IPA never leaves this device.)"];
            } else {
                [logLines addObject:@"OTA: iOS fetches the manifest over trusted HTTPS only; this loopback HTTP manifest is rejected without a fetch on stock iOS (no manifest-server GET lines will follow). Reliable route: install with your own signing tool."];
            }
        } else {
            report.errorMessage = @"itms-services openURL failed";
            [logLines addObject:@"OTA: openURL failed"];
        }
    }
    return report;
}

+ (void)scheduleServerStop {
    if (gServerTimer) dispatch_source_cancel(gServerTimer);
    gServerTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                          dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(gServerTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER, (uint64_t)(1 * NSEC_PER_SEC));
    dispatch_source_t timer = gServerTimer;
    dispatch_source_set_event_handler(gServerTimer, ^{
        @synchronized (self) {
            [gServer stop];
            gServer = nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gOTABackgroundTask != UIBackgroundTaskInvalid) {
                [UIApplication.sharedApplication endBackgroundTask:gOTABackgroundTask];
                gOTABackgroundTask = UIBackgroundTaskInvalid;
            }
        });
        if (timer) dispatch_source_cancel(timer);
    });
    dispatch_resume(gServerTimer);
}

+ (NSDictionary<NSString *, NSString *> *)ipaInfoAtPath:(NSString *)ipaPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *extract = [[IRPaths work] stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"info-%@", NSUUID.UUID.UUIDString]];
    NSError *error = nil;
    if (![IRArchive extractZipAtPath:ipaPath toDirectory:extract error:&error]) {
        IRLogf(@"ipaInfo extract failed: %@", error.localizedDescription);
        return nil;
    }

    NSString *payload = [extract stringByAppendingPathComponent:@"Payload"];
    NSString *appName = nil;
    for (NSString *name in [fm contentsOfDirectoryAtPath:payload error:nil]) {
        if ([name.pathExtension isEqualToString:@"app"]) { appName = name; break; }
    }
    NSDictionary *info = nil;
    if (appName) {
        NSString *plist = [[payload stringByAppendingPathComponent:appName] stringByAppendingPathComponent:@"Info.plist"];
        info = [NSDictionary dictionaryWithContentsOfFile:plist];
    }
    [fm removeItemAtPath:extract error:nil];

    if (![info isKindOfClass:NSDictionary.class]) return nil;
    NSString *title = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: appName.stringByDeletingPathExtension;
    return @{
        @"bundleID": info[@"CFBundleIdentifier"] ?: @"",
        @"title": title ?: @"",
        @"version": info[@"CFBundleShortVersionString"] ?: @"",
        @"appName": appName ?: @"",
    };
}

@end

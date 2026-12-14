#import "IRHelperBuilder.h"
#import "IRArchive.h"
#import "IRLog.h"
#import "IRLocalize.h"
#import "IRPaths.h"

#import <UIKit/UIKit.h>
#import <CoreImage/CoreImage.h>

#import <sys/stat.h>
#include <unistd.h>

static NSString *const IRHelperExecutable = @"HelperDecrypt";
static NSString *const IRHelperBundleName = @"HelperDecrypt.app";

@interface IRHelperBuilder ()
+ (BOOL)copyTree:(NSString *)src to:(NSString *)dst error:(NSError **)error;
+ (NSString *)sanitized:(NSString *)value;
/* embed_ipa.sh SINF replication: copy the main .sinf to every
 * SinfReplicationPaths location in SC_Info/Manifest.plist. */
+ (NSUInteger)replicateSinfIn:(NSString *)embeddedAppDir;
/* Color-inverted copy of an app icon, so the helper is visually distinct
 * from iRewind on the Home Screen. nil on failure (caller copies the
 * original icon instead). */
+ (NSData *)invertedIconPNGAtPath:(NSString *)path;
@end

@implementation IRHelperBuilder

+ (void)buildHelperForIPAAtPath:(NSString *)ipaPath
                       progress:(IRHelperProgress)progress
                     completion:(IRHelperCompletion)completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        NSString *path = [self buildHelperForIPAAtPath:ipaPath error:&error log:progress];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(path, error);
        });
    });
}

+ (nullable NSString *)buildHelperForIPAAtPath:(NSString *)ipaPath
                                         error:(NSError **)error
                                           log:(IRHelperProgress)log {
    NSFileManager *fm = NSFileManager.defaultManager;
    void (^emit)(NSString *) = ^(NSString *line) {
        IRLogf(@"helper: %@", line);
        if (log) {
            dispatch_async(dispatch_get_main_queue(), ^{ log(line); });
        }
    };

    [IRPaths prepare];
    NSString *work = [[IRPaths work] stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"helper-%@", NSUUID.UUID.UUIDString]];
    NSString *extract = [work stringByAppendingPathComponent:@"extract"];
    NSString *stage = [work stringByAppendingPathComponent:@"stage"];
    /* A valid IPA is Payload/<App>.app at the zip root. Zipping `stage`
     * (which contains only Payload/) is what produces that; zipping the
     * .app directory itself produced "no Payload" IPAs. */
    NSString *helperApp = [[stage stringByAppendingPathComponent:@"Payload"]
                           stringByAppendingPathComponent:IRHelperBundleName];
    [fm createDirectoryAtPath:helperApp withIntermediateDirectories:YES attributes:nil error:nil];

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wblock-capture-autoreleasing"
    NSError * __autoreleasing *errorOut = error;
    NSString * (^fail)(NSString *) = ^NSString *(NSString *message) {
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:@"com.yuki1018.irewind.helper" code:1
                                      userInfo:@{NSLocalizedDescriptionKey: message}];
        }
        emit(message);
        [fm removeItemAtPath:work error:nil];
        return nil;
    };
#pragma clang diagnostic pop

    emit(IRLocalized(@"helper.extract"));
    NSError *zipError = nil;
    if (![IRArchive extractZipAtPath:ipaPath toDirectory:extract error:&zipError]) {
        return fail([NSString stringWithFormat:IRLocalized(@"helper.failExtract"), zipError.localizedDescription ?: @"unknown"]);
    }

    NSString *payload = [extract stringByAppendingPathComponent:@"Payload"];
    NSString *targetAppName = nil;
    for (NSString *name in [fm contentsOfDirectoryAtPath:payload error:nil]) {
        if ([name.pathExtension isEqualToString:@"app"]) { targetAppName = name; break; }
    }
    if (!targetAppName) return fail(IRLocalized(@"helper.failNoApp"));

    NSString *targetSrc = [payload stringByAppendingPathComponent:targetAppName];
    NSDictionary *targetInfo = [NSDictionary dictionaryWithContentsOfFile:
                                [targetSrc stringByAppendingPathComponent:@"Info.plist"]];
    if (![targetInfo isKindOfClass:NSDictionary.class]) {
        return fail(IRLocalized(@"helper.failInfo"));
    }
    NSString *bundleID = targetInfo[@"CFBundleIdentifier"] ?: @"app";
    NSString *version = targetInfo[@"CFBundleShortVersionString"] ?: @"0";
    NSString *exeName = targetInfo[@"CFBundleExecutable"] ?: targetAppName.stringByDeletingPathExtension;
    /* FairPlayed embed_ipa.sh: stored WITHOUT the .app suffix so codesign
     * treats the payload as plain resources. */
    NSString *targetBase = targetAppName.stringByDeletingPathExtension;

    emit([NSString stringWithFormat:IRLocalized(@"helper.target"), bundleID, version, targetAppName]);

    emit(IRLocalized(@"helper.embedding"));
    NSString *embedRoot = [helperApp stringByAppendingPathComponent:@"EmbeddedTarget"];
    NSString *embedDest = [embedRoot stringByAppendingPathComponent:targetBase];
    NSError *copyError = nil;
    if (![self copyTree:targetSrc to:embedDest error:&copyError]) {
        return fail([NSString stringWithFormat:IRLocalized(@"helper.failCopy"), copyError.localizedDescription ?: @"unknown"]);
    }
    /* watchOS binaries are not decryptable on iPhone (embed_ipa.sh). */
    [fm removeItemAtPath:[embedDest stringByAppendingPathComponent:@"Watch"] error:nil];

    /* License replication + presence check (embed_ipa.sh). Nested
     * SC_Info dirs ship without a .sinf; installd would copy the main
     * one at install time, but a signing tool installing the helper
     * will not — so replicate here. */
    NSUInteger replicated = [self replicateSinfIn:embedDest];
    if (replicated) {
        emit([NSString stringWithFormat:@"replicated main .sinf to %lu nested SC_Info location(s)", (unsigned long)replicated]);
    }
    NSString *manifestPath = [[embedDest stringByAppendingPathComponent:@"SC_Info"]
                              stringByAppendingPathComponent:@"Manifest.plist"];
    NSDictionary *manifest = [NSDictionary dictionaryWithContentsOfFile:manifestPath];
    NSString *mainSinfRel = nil;
    NSArray *sinfPaths = [manifest[@"SinfPaths"] isKindOfClass:NSArray.class] ? manifest[@"SinfPaths"] : nil;
    if (sinfPaths.count) {
        id first = sinfPaths[0];
        if ([first isKindOfClass:NSString.class]) mainSinfRel = first;
    }
    if (!mainSinfRel.length) mainSinfRel = [NSString stringWithFormat:@"SC_Info/%@.sinf", exeName];
    BOOL hasSinf = [fm fileExistsAtPath:[embedDest stringByAppendingPathComponent:mainSinfRel]];
    if (!hasSinf) {
        emit(IRLocalized(@"helper.warnNoSinf"));
    }

    emit(IRLocalized(@"helper.copyingExe"));
    NSString *ownExe = NSBundle.mainBundle.executablePath;
    NSString *helperExe = [helperApp stringByAppendingPathComponent:IRHelperExecutable];
    if (!ownExe.length || ![fm fileExistsAtPath:ownExe]) {
        return fail(IRLocalized(@"helper.failExe"));
    }
    [fm removeItemAtPath:helperExe error:nil];
    if (![fm copyItemAtPath:ownExe toPath:helperExe error:&copyError]) {
        return fail([NSString stringWithFormat:IRLocalized(@"helper.failExeCopy"), copyError.localizedDescription ?: @"unknown"]);
    }
    [fm setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:helperExe error:nil];

    /* Language resources: without the .lproj/Localizable.strings tables the
     * helper binary's IRLocalized() falls back to raw keys, so the helper
     * screen showed "helperMode.title" / "helperMode.explain" verbatim.
     * Copy every .lproj from our own bundle into the helper bundle. */
    emit(IRLocalized(@"helper.resources"));
    NSString *resourcePath = NSBundle.mainBundle.resourcePath;
    for (NSString *name in [fm contentsOfDirectoryAtPath:resourcePath error:nil]) {
        if (![name.pathExtension isEqualToString:@"lproj"]) continue;
        NSString *src = [resourcePath stringByAppendingPathComponent:name];
        NSString *dst = [helperApp stringByAppendingPathComponent:name];
        if (![self copyTree:src to:dst error:&copyError]) {
            return fail([NSString stringWithFormat:IRLocalized(@"helper.failCopy"), copyError.localizedDescription ?: @"unknown"]);
        }
    }

    /* App icons (legacy Icon-*.png at the bundle root) travel with the
     * helper too, color-inverted so the helper is visually distinct from
     * iRewind on the Home Screen. Falls back to the original icon if
     * inversion fails. */
    for (NSString *name in [fm contentsOfDirectoryAtPath:resourcePath error:nil]) {
        if (![name hasPrefix:@"Icon-"] || ![name.pathExtension isEqualToString:@"png"]) continue;
        NSString *src = [resourcePath stringByAppendingPathComponent:name];
        NSString *dst = [helperApp stringByAppendingPathComponent:name];
        NSData *inverted = [self invertedIconPNGAtPath:src];
        if (inverted) {
            [inverted writeToFile:dst atomically:YES];
        } else {
            [fm copyItemAtPath:src toPath:dst error:nil];
        }
    }

    /* Localized Home Screen name: write InfoPlist.strings into each copied
     * .lproj using that language's helperMode.title, so iOS picks the name
     * matching the system language automatically. The helper has no
     * language setting of its own (it starts decrypting on launch); its UI
     * strings already follow the system language via IRLocalized(). */
    for (NSString *name in [fm contentsOfDirectoryAtPath:helperApp error:nil]) {
        if (![name.pathExtension isEqualToString:@"lproj"]) continue;
        NSString *lproj = [helperApp stringByAppendingPathComponent:name];
        NSBundle *bundle = [NSBundle bundleWithPath:lproj];
        NSString *title = [bundle localizedStringForKey:@"helperMode.title"
                                                  value:@"iRewind Helper"
                                                  table:@"Localizable"];
        if (!title.length) title = @"iRewind Helper";
        NSDictionary *strings = @{@"CFBundleDisplayName": title,
                                  @"CFBundleName": title};
        [strings writeToFile:[lproj stringByAppendingPathComponent:@"InfoPlist.strings"]
                  atomically:YES];
    }

    emit(IRLocalized(@"helper.writingPlist"));
    NSMutableDictionary *info = [[NSBundle.mainBundle.infoDictionary mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
    info[@"CFBundleExecutable"] = IRHelperExecutable;
    info[@"CFBundleName"] = IRHelperExecutable;
    info[@"CFBundleDisplayName"] = @"iRewind Helper";
    info[@"CFBundleIdentifier"] = @"com.yuki1018.irewind.helper";
    info[@"CFBundlePackageType"] = @"APPL";
    info[@"MinimumOSVersion"] = @"15.0";
    info[@"UIFileSharingEnabled"] = @YES;
    info[@"LSSupportsOpeningDocumentsInPlace"] = @YES;
    info[@"IRHelperMode"] = @YES;
    info[@"IRHelperTargetBundleID"] = bundleID;
    info[@"IRHelperTargetVersion"] = version;
    info[@"IRHelperTargetApp"] = targetBase;
    info[@"IRHelperTargetExecutable"] = exeName;
    info[@"IRHelperHasSinf"] = @(hasSinf);
    NSString *helperPlist = [helperApp stringByAppendingPathComponent:@"Info.plist"];
    if (![info writeToFile:helperPlist atomically:YES]) {
        return fail(IRLocalized(@"helper.failPlist"));
    }
    [[NSData data] writeToFile:[helperApp stringByAppendingPathComponent:@"PkgInfo"] atomically:YES];

    NSString *fileName = [NSString stringWithFormat:@"Helper_%@_%@.ipa",
                          [self sanitized:bundleID], [self sanitized:version]];
    NSString *outPath = [[IRPaths helpers] stringByAppendingPathComponent:fileName];
    emit(IRLocalized(@"helper.zipping"));
    NSError *zipOutError = nil;
    if (![IRArchive createZipFromDirectory:stage atPath:outPath error:&zipOutError]) {
        return fail([NSString stringWithFormat:IRLocalized(@"helper.failZip"), zipOutError.localizedDescription ?: @"unknown"]);
    }

    /* Verify the produced IPA really is Payload/<helper>.app carrying
     * both the executable and the embedded target. */
    NSString *verifyDir = [work stringByAppendingPathComponent:@"verify"];
    if ([IRArchive extractZipAtPath:outPath toDirectory:verifyDir error:nil]) {
        NSString *verifyApp = [[verifyDir stringByAppendingPathComponent:@"Payload"]
                               stringByAppendingPathComponent:IRHelperBundleName];
        BOOL payloadOK = [fm fileExistsAtPath:[verifyDir stringByAppendingPathComponent:@"Payload"]];
        BOOL exeOK = [fm fileExistsAtPath:[verifyApp stringByAppendingPathComponent:IRHelperExecutable]];
        BOOL embeddedOK = [fm fileExistsAtPath:[verifyApp stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"EmbeddedTarget/%@/Info.plist", targetBase]]];
        BOOL resourcesOK = [fm fileExistsAtPath:[verifyApp stringByAppendingPathComponent:@"en.lproj/Localizable.strings"]];
        emit([NSString stringWithFormat:IRLocalized(@"helper.verify"),
              (payloadOK && exeOK) ? IRLocalized(@"helper.ok") : IRLocalized(@"helper.ng"),
              embeddedOK ? IRLocalized(@"helper.ok") : IRLocalized(@"helper.ng"),
              hasSinf ? IRLocalized(@"helper.ok") : IRLocalized(@"helper.none")]);
        if (!payloadOK || !exeOK || !embeddedOK || !resourcesOK) {
            return fail(IRLocalized(@"helper.failVerify"));
        }
    }

    emit([NSString stringWithFormat:IRLocalized(@"helper.done"), outPath]);
    [fm removeItemAtPath:work error:nil];
    return outPath;
}

/* embed_ipa.sh lines 19-35, in Objective-C. Returns files replicated. */
+ (NSUInteger)replicateSinfIn:(NSString *)embeddedAppDir {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *manPath = [[embeddedAppDir stringByAppendingPathComponent:@"SC_Info"]
                         stringByAppendingPathComponent:@"Manifest.plist"];
    NSDictionary *man = [NSDictionary dictionaryWithContentsOfFile:manPath];
    if (![man isKindOfClass:NSDictionary.class]) return 0;
    NSArray *sinfPaths = man[@"SinfPaths"];
    NSArray *reps = man[@"SinfReplicationPaths"];
    if (![sinfPaths isKindOfClass:NSArray.class] || sinfPaths.count == 0) return 0;
    NSString *mainSinf = sinfPaths[0];
    if (![mainSinf isKindOfClass:NSString.class] || !mainSinf.length) return 0;
    NSString *src = [embeddedAppDir stringByAppendingPathComponent:mainSinf];
    if (![fm fileExistsAtPath:src]) return 0;
    if (![reps isKindOfClass:NSArray.class]) return 0;

    NSUInteger done = 0;
    for (id raw in reps) {
        if (![raw isKindOfClass:NSString.class]) continue;
        NSString *p = raw;
        if ([p hasPrefix:@"Watch/"]) continue;
        BOOL unsafe = NO;
        for (NSString *comp in [p pathComponents]) {
            if ([comp isEqualToString:@".."]) { unsafe = YES; break; }
        }
        if (unsafe) continue;
        NSString *dst = [embeddedAppDir stringByAppendingPathComponent:p];
        if ([fm fileExistsAtPath:dst]) continue;
        [fm createDirectoryAtPath:dst.stringByDeletingLastPathComponent
      withIntermediateDirectories:YES attributes:nil error:nil];
        if ([fm copyItemAtPath:src toPath:dst error:nil]) done++;
    }
    return done;
}

+ (BOOL)copyTree:(NSString *)src to:(NSString *)dst error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:error];
    if (error && *error) return NO;

    NSDirectoryEnumerator *en = [fm enumeratorAtPath:src];
    for (NSString *rel in en) {
        NSString *s = [src stringByAppendingPathComponent:rel];
        NSString *d = [dst stringByAppendingPathComponent:rel];
        struct stat st;
        if (lstat(s.fileSystemRepresentation, &st) != 0) continue;

        if (S_ISLNK(st.st_mode)) {
            char buf[1024];
            ssize_t n = readlink(s.fileSystemRepresentation, buf, sizeof buf - 1);
            if (n <= 0) continue;
            buf[n] = '\0';
            [fm removeItemAtPath:d error:nil];
            [fm createSymbolicLinkAtPath:d withDestinationPath:@(buf) error:nil];
        } else if (S_ISDIR(st.st_mode)) {
            [fm createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
        } else if (S_ISREG(st.st_mode)) {
            [fm removeItemAtPath:d error:nil];
            if (![fm copyItemAtPath:s toPath:d error:error]) return NO;
            mode_t perm = (mode_t)(st.st_mode & 0777);
            if (perm) [fm setAttributes:@{NSFilePosixPermissions: @(perm)} ofItemAtPath:d error:nil];
        }
    }
    return YES;
}

+ (NSString *)sanitized:(NSString *)value {
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < value.length; i++) {
        unichar c = [value characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_';
        [out appendString:ok ? [NSString stringWithCharacters:&c length:1] : @"_"];
    }
    return out.length ? out : @"app";
}

+ (NSData *)invertedIconPNGAtPath:(NSString *)path {
    CIImage *image = [CIImage imageWithContentsOfURL:[NSURL fileURLWithPath:path]];
    if (!image) return nil;
    CIFilter *filter = [CIFilter filterWithName:@"CIColorInvert"];
    [filter setValue:image forKey:kCIInputImageKey];
    CIImage *output = filter.outputImage;
    if (!output) return nil;
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        context = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @YES}];
    });
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    NSData *png = [context PNGRepresentationOfImage:output
                                             format:kCIFormatRGBA8
                                         colorSpace:space
                                            options:@{}];
    CGColorSpaceRelease(space);
    return png;
}

@end

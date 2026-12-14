#import "IRDecryptor.h"
#import "IRArchive.h"
#import "IRLog.h"
#import "IRPaths.h"
#import "fpcore.h"

#import <sys/stat.h>

/* Bridges fpcore's C log callback to an Objective-C block (emit). */
static void IRFPLogBridge(void *ctx, const char *msg) {
    void (^block)(NSString *) = (__bridge void (^)(NSString *))ctx;
    if (block && msg) block([NSString stringWithUTF8String:msg]);
}

@interface IRDecryptor ()
+ (NSArray<NSString *> *)machOsUnder:(NSString *)root;
+ (void)copyTree:(NSString *)src to:(NSString *)dst skipped:(NSMutableArray *)skipped;
+ (NSDictionary *)infoAt:(NSString *)appDir;
/* Shared exporter core (FairPlayed embeddedExport):
 * copy srcApp (skipping SC_Info, which the sandbox cannot read and a
 * decrypted IPA does not need) into work/Payload/<outputAppName>,
 * decrypt every Mach-O from its source path into the copy, then zip
 * work/ — so the IPA's Payload/<outputAppName> is correct by
 * construction. outputBase names the file: <outputBase>-decrypted.ipa
 * (or -PARTIAL when some binaries failed, as upstream does). */
+ (IRDecryptReport *)exportSourceApp:(NSString *)srcAppDir
                      outputAppName:(NSString *)outputAppName
                         outputBase:(NSString *)outputBase
                        toDirectory:(NSString *)outputDirectory
                                log:(void (^_Nullable)(NSString *line))log;
@end

@implementation IRDecryptor

+ (NSDictionary *)infoAt:(NSString *)appDir {
    NSString *path = [appDir stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:path];
    return [info isKindOfClass:NSDictionary.class] ? info : @{};
}

/* FairPlayed FPRunner.machOsUnder, verbatim. */
+ (NSArray<NSString *> *)machOsUnder:(NSString *)root {
    NSMutableArray *out = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
    for (NSString *rel in en) {
        NSDictionary *attrs = en.fileAttributes;
        if (![attrs.fileType isEqualToString:NSFileTypeRegular]) continue;
        if ([attrs[NSFileSize] unsignedLongLongValue] < 4096) continue;
        NSString *full = [root stringByAppendingPathComponent:rel];
        if (fp_is_macho(full.fileSystemRepresentation)) [out addObject:rel];
    }
    return out;
}

/* FairPlayed FPRunner.copyTree, verbatim: SC_Info is skipped (the app
 * sandbox denies reading its contents even inside our own bundle; only
 * fairplayd needs it, at the source path), everything else is copied
 * tolerating unreadable items. */
+ (void)copyTree:(NSString *)src to:(NSString *)dst skipped:(NSMutableArray *)skipped {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:nil];
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:src];
    for (NSString *rel in en) {
        NSString *type = en.fileAttributes.fileType;
        NSString *s = [src stringByAppendingPathComponent:rel];
        NSString *d = [dst stringByAppendingPathComponent:rel];
        if ([rel.lastPathComponent isEqualToString:@"SC_Info"]) {
            [en skipDescendants];
            [skipped addObject:rel];
            continue;
        }
        if ([type isEqualToString:NSFileTypeDirectory]) {
            [fm createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
        } else if ([type isEqualToString:NSFileTypeSymbolicLink]) {
            NSString *target = [fm destinationOfSymbolicLinkAtPath:s error:nil];
            if (!target || ![fm createSymbolicLinkAtPath:d withDestinationPath:target error:nil]) {
                [skipped addObject:rel];
            }
        } else if (![fm copyItemAtPath:s toPath:d error:nil]) {
            [skipped addObject:rel];
        }
    }
}

#pragma mark - shared exporter

+ (IRDecryptReport *)exportSourceApp:(NSString *)srcAppDir
                      outputAppName:(NSString *)outputAppName
                         outputBase:(NSString *)outputBase
                        toDirectory:(NSString *)outputDirectory
                                log:(void (^)(NSString *))log {
    NSFileManager *fm = NSFileManager.defaultManager;
    IRDecryptReport *report = [IRDecryptReport new];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    void (^emit)(NSString *) = ^(NSString *line) {
        [lines addObject:line];
        IRLogf(@"%@", line);
        if (log) log(line);
    };

    NSDictionary *info = [self infoAt:srcAppDir];
    if (!info.count) {
        report.success = NO;
        report.failures = @[@"Info.plist unreadable"];
        report.lines = @[[NSString stringWithFormat:@"cannot read %@/Info.plist", srcAppDir]];
        if (log) log(report.lines.firstObject);
        return report;
    }
    NSString *exeName = info[@"CFBundleExecutable"] ?: outputAppName.stringByDeletingPathExtension;
    emit([NSString stringWithFormat:@"app %@ %@ (%@) src=%@",
          info[@"CFBundleIdentifier"] ?: @"?", info[@"CFBundleShortVersionString"] ?: @"0",
          outputAppName, srcAppDir]);

    NSString *work = [[IRPaths work] stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"export-%@", NSUUID.UUID.UUIDString]];
    NSString *appDst = [[work stringByAppendingPathComponent:@"Payload"]
                        stringByAppendingPathComponent:outputAppName];
    [fm createDirectoryAtPath:appDst.stringByDeletingLastPathComponent
      withIntermediateDirectories:YES attributes:nil error:nil];

    NSMutableArray *skipped = [NSMutableArray array];
    [self copyTree:srcAppDir to:appDst skipped:skipped];
    emit([NSString stringWithFormat:@"copied bundle, skipped %lu unreadable item(s)%@",
          (unsigned long)skipped.count,
          skipped.count ? [NSString stringWithFormat:@": %@", [skipped componentsJoinedByString:@", "]] : @""]);

    NSArray<NSString *> *machOs = [self machOsUnder:srcAppDir];
    if (machOs.count == 0) {
        /* Enumerating the source can itself be denied while the copy
         * above succeeded; the container copy is always enumerable. */
        machOs = [self machOsUnder:appDst];
        emit([NSString stringWithFormat:@"source enumeration empty; using copy (%lu Mach-O)", (unsigned long)machOs.count]);
    }
    if (machOs.count == 0) {
        emit(@"no Mach-O found");
        report.success = NO;
        report.failures = @[@"no Mach-O"];
        report.lines = lines;
        [fm removeItemAtPath:work error:nil];
        return report;
    }

    BOOL mainOK = NO;
    for (NSString *rel in machOs) {
        @autoreleasepool {
            NSString *src = [srcAppDir stringByAppendingPathComponent:rel];
            NSString *dst = [appDst stringByAppendingPathComponent:rel];
            /* copyTree may have skipped this file (unreadable in the copy);
             * create its parent so the decrypt output has a home. */
            [fm createDirectoryAtPath:dst.stringByDeletingLastPathComponent
              withIntermediateDirectories:YES attributes:nil error:nil];
            id fpCtx = [emit copy];
            int r = fp_decrypt_file(src.fileSystemRepresentation,
                                       dst.fileSystemRepresentation,
                                       IRFPLogBridge, (__bridge void *)fpCtx);
            if (r == 0) {
                report.decrypted++;
                if ([rel isEqualToString:exeName]) mainOK = YES;
                emit([NSString stringWithFormat:@"[decrypted] %@", rel]);
            } else if (r == 1) {
                report.plain++;
                if ([rel isEqualToString:exeName]) mainOK = YES;
                emit([NSString stringWithFormat:@"[plain]     %@", rel]);
            } else {
                report.failed++;
                [failures addObject:rel];
                emit([NSString stringWithFormat:@"[FAILED]    %@", rel]);
            }
        }
    }

    report.success = (report.failed == 0 && mainOK);
    report.failures = failures;

    [fm createDirectoryAtPath:outputDirectory withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *ipaName = [NSString stringWithFormat:@"%@%@.ipa", outputBase, report.success ? @"-decrypted" : @"-PARTIAL"];
    NSString *outPath = [outputDirectory stringByAppendingPathComponent:ipaName];
    [fm removeItemAtPath:outPath error:nil];

    NSError *zipError = nil;
    if (![IRArchive createZipFromDirectory:work atPath:outPath error:&zipError]) {
        emit([NSString stringWithFormat:@"zip failed: %@", zipError.localizedDescription]);
        report.success = NO;
        [failures addObject:zipError.localizedDescription ?: @"zip failed"];
        report.failures = failures;
    } else {
        report.outputPath = outPath;
        emit([NSString stringWithFormat:@"wrote %@", outPath]);
    }

    report.lines = lines;
    [fm removeItemAtPath:work error:nil];
    return report;
}

#pragma mark - FairPlayed embedded export (helper bundle)

+ (IRDecryptReport *)decryptEmbeddedTargetAt:(NSString *)targetRoot
                                 toDirectory:(NSString *)outputDirectory
                                         log:(void (^)(NSString *))log {
    NSFileManager *fm = NSFileManager.defaultManager;
    IRDecryptReport *combined = [IRDecryptReport new];
    NSMutableArray *failures = [NSMutableArray array];
    NSMutableArray *lines = [NSMutableArray array];
    NSMutableArray *outputs = [NSMutableArray array];
    BOOL allOK = YES;

    /* FairPlayed logEnvironment-style diagnostics. The bundle location is
     * decisive: fairplayd/System Policy can read installed BUNDLES but not
     * app DATA containers. A helper installed into a data container (e.g.
     * LiveContainer's Documents/Applications/<helper>.app, or an extracted
     * .app opened from Documents) therefore fails every mremap attempt with
     * ENOMEM even though our own process can read the files fine — name
     * that case explicitly instead of leaving a cryptic errno. */
    NSString *bundlePath = NSBundle.mainBundle.bundlePath;
    NSString *bundleLine = [NSString stringWithFormat:@"bundle: %@", bundlePath];
    [lines addObject:bundleLine];
    IRLogf(@"%@", bundleLine);
    if (log) log(bundleLine);
    BOOL inDataContainer = [bundlePath containsString:@"/Containers/Data/Application/"]
        || [bundlePath hasPrefix:NSHomeDirectory()];
    if (inDataContainer) {
        NSString *warn = [NSString stringWithFormat:
            @"WARNING: helper bundle is inside an app DATA container (%@). "
            @"fairplayd cannot read data containers, so mremap_encrypted will fail (ENOMEM) in every mode. "
            @"Install the helper with AltStore/Sideloadly/TrollStore so its .app lands in the system "
            @"Bundle container (Containers/Bundle/Application), then reopen it.", bundlePath];
        [lines addObject:warn];
        IRLogf(@"%@", warn);
        if (log) log(warn);
    }

    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:targetRoot error:nil];
    if (names.count == 0) {
        combined.success = NO;
        combined.failures = @[@"no embedded target"];
        combined.lines = @[[NSString stringWithFormat:@"no app under %@ (EmbeddedTarget missing or empty)", targetRoot]];
        IRLogf(@"%@", combined.lines.firstObject);
        if (log) log(combined.lines.firstObject);
        return combined;
    }

    for (NSString *name in names) {
        NSString *src = [targetRoot stringByAppendingPathComponent:name];
        NSDictionary *info = [self infoAt:src];
        if (!info.count) {
            [lines addObject:[NSString stringWithFormat:@"skip %@ (no Info.plist)", name]];
            continue;
        }
        /* SC_Info diagnostic (FairPlayed embeddedExperiment logs the same):
         * fairplayd needs <exe>.sinf next to each binary. Listing can be
         * sandbox-denied inside a real bundle even when the file exists, so
         * only a non-empty listing without the exe's .sinf is definitive. */
        NSArray<NSString *> *scContents = [fm contentsOfDirectoryAtPath:
            [src stringByAppendingPathComponent:@"SC_Info"] error:nil];
        NSString *scLine = [NSString stringWithFormat:@"[%@] SC_Info: %@", name,
            scContents.count ? [scContents componentsJoinedByString:@", "]
                             : @"(missing or sandbox-unreadable)"];
        [lines addObject:scLine];
        IRLogf(@"%@", scLine);
        if (log) log(scLine);
        NSString *defaultExe = [name.pathExtension isEqualToString:@"app"] ? name.stringByDeletingPathExtension : name;
        NSString *exeName = info[@"CFBundleExecutable"] ?: defaultExe;
        NSString *sinfName = [exeName stringByAppendingPathExtension:@"sinf"];
        if (scContents.count && sinfName.length && ![scContents containsObject:sinfName]) {
            NSString *missing = [NSString stringWithFormat:
                @"WARNING: %@ not found in %@/SC_Info — fairplayd needs it next to the binary; "
                @"rebuild the helper from an IPA that contains SC_Info.", sinfName, name];
            [lines addObject:missing];
            IRLogf(@"%@", missing);
            if (log) log(missing);
        }
        /* FairPlayed stores the target without .app (so codesign treats
         * it as plain resources); the exported IPA restores it:
         * Payload/<Name>.app. Tolerate a legacy .app-suffixed entry too. */
        NSString *base = [name.pathExtension isEqualToString:@"app"] ? name.stringByDeletingPathExtension : name;
        NSString *outputAppName = [base stringByAppendingPathExtension:@"app"];
        IRDecryptReport *one = [self exportSourceApp:src
                                      outputAppName:outputAppName
                                         outputBase:base
                                        toDirectory:outputDirectory
                                                log:log];
        combined.decrypted += one.decrypted;
        combined.plain += one.plain;
        combined.failed += one.failed;
        [failures addObjectsFromArray:one.failures ?: @[]];
        [lines addObjectsFromArray:one.lines ?: @[]];
        if (one.outputPath) [outputs addObject:one.outputPath];
        if (!one.success) allOK = NO;
    }

    combined.success = allOK && combined.failed == 0 && outputs.count > 0;
    combined.failures = failures;
    combined.lines = lines;
    combined.outputPath = outputs.firstObject;
    return combined;
}

#pragma mark - verify

+ (BOOL)verifyIPAAtPath:(NSString *)ipaPath {
    NSString *extract = [[IRPaths work] stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"verify-%@", NSUUID.UUID.UUIDString]];
    NSError *error = nil;
    if (![IRArchive extractZipAtPath:ipaPath toDirectory:extract error:&error]) {
        IRLogf(@"verify: extract failed: %@", error.localizedDescription);
        return NO;
    }
    BOOL ok = YES;
    NSUInteger examined = 0, stillEncrypted = 0;
    for (NSString *rel in [self machOsUnder:extract]) {
        fp_slice_t slices[FP_MAX_SLICES];
        int count = 0;
        char err[256] = {0};
        if (fp_parse([extract stringByAppendingPathComponent:rel].fileSystemRepresentation,
                        slices, FP_MAX_SLICES, &count, err, sizeof err) != 0) {
            continue;
        }
        examined++;
        for (int i = 0; i < count; i++) {
            if (slices[i].has_enc && slices[i].cryptid != 0) {
                ok = NO;
                stillEncrypted++;
                IRLogf(@"verify: still encrypted %@ (cryptid=%u)", rel, slices[i].cryptid);
            }
        }
    }
    IRLogf(@"verify: %lu Mach-O examined, %lu encrypted slices", (unsigned long)examined, (unsigned long)stillEncrypted);
    [NSFileManager.defaultManager removeItemAtPath:extract error:nil];
    return ok && examined > 0;
}

@end

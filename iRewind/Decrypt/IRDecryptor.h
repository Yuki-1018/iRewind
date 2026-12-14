#import <Foundation/Foundation.h>
#import "IRModels.h"

NS_ASSUME_NONNULL_BEGIN

/*
 * On-device FairPlay decryption, ported from FairPlayed
 * (https://github.com/morzelowski/FairPlayed, main.m FPRunner) onto
 * FairPlayed's fpcore (fetched at build time, see scripts/fetch-fairplayed.sh). fairplayd only reads binaries + SC_Info from
 * installed-bundle paths, never from app data containers, so the one
 * supported source is FairPlayed's primary exporter:
 *
 *  - the target embedded inside a decrypt-helper app's own bundle
 *    (EmbeddedTarget/<Name>, no .app suffix — see IRHelperBuilder).
 *
 */
@interface IRDecryptor : NSObject

/* FairPlayed embeddedExport: decrypt every entry under EmbeddedTarget/
 * (each a complete app copy stored without the .app suffix) and pack
 * Documents/Decrypted/<Name>-decrypted.ipa (or -PARTIAL). */
+ (IRDecryptReport *)decryptEmbeddedTargetAt:(NSString *)targetRoot
                                 toDirectory:(NSString *)outputDirectory
                                         log:(void (^_Nullable)(NSString *line))log;

/* YES when every arm64 Mach-O in the IPA reports cryptid 0 (and at least
 * one Mach-O was examined). Mirrors FairPlayed's verify_ipa.sh. */
+ (BOOL)verifyIPAAtPath:(NSString *)ipaPath;

@end

NS_ASSUME_NONNULL_END

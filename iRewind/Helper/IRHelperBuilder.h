#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^IRHelperProgress)(NSString *status);
typedef void (^IRHelperCompletion)(NSString *_Nullable helperIPA, NSError *_Nullable error);

/*
 * Builds a decrypt-helper IPA on-device, following FairPlayed's
 * embed_ipa.sh + embeddedExport layout (https://github.com/morzelowski/FairPlayed):
 *
 *   Payload/HelperDecrypt.app/
 *     HelperDecrypt                    (this binary, helper mode)
 *     EmbeddedTarget/<TargetName>/     (target .app WITHOUT the .app
 *        ...                           suffix, Watch/ removed, main
 *                                       .sinf replicated to every
 *                                       SinfReplicationPaths entry)
 *
 * The suffix-less embedding is load-bearing: signing tools then treat
 * the target as plain resources and never try to provision/sign the
 * target's own bundle ID. The Payload/ wrapper at the zip root is what
 * makes the output a valid IPA at all.
 *
 * fairplayd refuses app data containers, so the target must sit inside
 * the helper's signed bundle; once installed with any signing tool
 * (AltStore / Sideloadly / TrollStore ...) the helper decrypts it on
 * launch into Documents/Decrypted. Written to Documents/Helpers; no
 * signing happens here.
 */
@interface IRHelperBuilder : NSObject

+ (void)buildHelperForIPAAtPath:(NSString *)ipaPath
                       progress:(nullable IRHelperProgress)progress
                     completion:(IRHelperCompletion)completion;

/* Synchronous core (call off the main thread). */
+ (nullable NSString *)buildHelperForIPAAtPath:(NSString *)ipaPath
                                         error:(NSError **)error
                                           log:(nullable IRHelperProgress)log;

@end

NS_ASSUME_NONNULL_END

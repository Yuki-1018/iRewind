#import <Foundation/Foundation.h>
#import "IRInstallReport.h"

NS_ASSUME_NONNULL_BEGIN

typedef void (^IRInstallCompletion)(IRInstallReport *report);

/*
 * Installs an IPA without any signing step.
 *
 * Two attempts, in order:
 *  1. LSApplicationWorkspace installApplication:options:error: (private SPI,
 *     used by TrollStore-class tools; needs install entitlement, and reports
 *     the exact failure when the entitlement is absent).
 *  2. itms-services OTA install through a loopback manifest server. iOS owns
 *     the actual install and will reject a package whose signature/profile it
 *     does not accept; the handoff result is reported honestly as `launched`.
 *
 * Metadata (bundleID/title/version) is read from the IPA's Info.plist when not
 * supplied by the caller.
 */
@interface IRInstaller : NSObject

+ (void)installIPAAtPath:(NSString *)ipaPath
              completion:(IRInstallCompletion)completion;

+ (void)installIPAAtPath:(NSString *)ipaPath
                bundleID:(nullable NSString *)bundleID
                   title:(nullable NSString *)title
                 version:(nullable NSString *)version
              completion:(IRInstallCompletion)completion;

/* @{bundleID, title, version, appName} from the app's Info.plist, or nil. */
+ (nullable NSDictionary<NSString *, NSString *> *)ipaInfoAtPath:(NSString *)ipaPath;

@end

NS_ASSUME_NONNULL_END

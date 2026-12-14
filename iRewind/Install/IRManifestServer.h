#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/*
 * A loopback HTTP server that exists only long enough to serve the IPA
 * package to the system installer (and, as a fallback, an OTA manifest).
 *
 * iOS fetches the OTA manifest over trusted HTTPS only, so stock iOS
 * rejects a loopback HTTP manifest before fetching it. IRInstaller
 * therefore generates the manifest via api.palera.in/genPlist (HTTPS)
 * pointing the software-package URL back here; the local manifest is kept
 * for privileged/older setups. Every request that arrives is logged
 * (`manifest-server: GET ...`), which distinguishes "rejected before
 * fetch" from "fetched but install rejected (signature/profile)".
 */
@interface IRManifestServer : NSObject

@property (nonatomic, readonly, nullable) NSString *manifestURLString;
@property (nonatomic, readonly, nullable) NSString *packageURLString;
/* Fired (on a background queue) after the IPA has been fully streamed to
 * the system installer, so the owner can extend the server's lifetime. */
@property (nonatomic, copy, nullable) void (^onPackageServed)(void);

- (instancetype)initWithIPAPath:(NSString *)ipaPath
                       bundleID:(NSString *)bundleID
                          title:(NSString *)title
                        version:(NSString *)version;

/* Returns self on success, nil (with error) on failure. */
- (nullable instancetype)start:(NSError **)error;
- (void)stop;

@end

NS_ASSUME_NONNULL_END

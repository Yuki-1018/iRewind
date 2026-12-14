#import <Foundation/Foundation.h>
#import "IRModels.h"

NS_ASSUME_NONNULL_BEGIN

/*
 * On-device ipatool engine (PancakeStore-LE fork, built by
 * scripts/build-go-bridge.sh into GoBridge/libPancakeIPATool.a +
 * libunicorn.a and linked with -force_load).
 *
 * This is the modern, server-current login/download protocol: bag fetch,
 * anisette provisioning by emulating Apple's ADI runtime (GSA MidService),
 * AMD machine-action challenges (RP/SP) answered via Store provisioning +
 * kbsync, and SAP signing by emulating Apple's signing machine under Unicorn
 * (TCI interpreter). The Objective-C MZFinance client remains as a fallback
 * for builds without the Go bridge.
 *
 * Session state (Go memory-keychain export + cookie jar + hardware ID) is
 * persisted as one Keychain item and handed back to the bridge on every call,
 * exactly like PancakeStore-LE's Swift layer does.
 *
 * All *Sync methods block; call them off the main thread (they refuse —
 * fail fast instead of hanging — if called on the main thread, so a
 * multi-minute Go call can never freeze the UI into a Watchdog kill).
 * The bridge itself serializes calls internally, and this wrapper
 * additionally saves state under a lock after every response (including
 * failures). Session/line-state readers above are main-thread safe.
 */
@interface IRGoBridge : NSObject

/* YES when the PancakeIPATool C symbols are linked into this binary. */
+ (BOOL)isAvailable;

/* Redirects fd 1 (stdout) into a pipe drained on a background queue, like
 * PancakeStore-LE's app layer: Go's fmt.Println stage logs ([GoBridge],
 * [ipatool], [ipatool/assets]) otherwise vanish on iOS, which made a
 * multi-minute first sign-in look frozen. Lines land in the app log
 * (IRLog, prefixed "go: ") — deliberately not streamed into UI buttons.
 * Call once at launch, before any bridge call. */
+ (void)startCapturingOutput;

/* Most recent line printed by the Go engine, or nil if none yet.
 * Main-thread safe: guarded by a dedicated lock held only for a pointer
 * swap — never the lock held across Go calls (watchdog 0x8BADF00D fix). */
+ (nullable NSString *)lastOutputLine;

/* YES when a saved Go login session exists (account + keychain state).
 * Main-thread safe: in-memory cached value, warmed off-main at launch;
 * never acquires the bridge lock or touches the Keychain on the main
 * thread. */
+ (BOOL)hasSession;
+ (void)clearSession;

/* Synchronous cores (blocking). Errors carry the bridge's stage message. */
+ (nullable IRAccount *)loginWithEmail:(NSString *)email
                              password:(NSString *)password
                              authCode:(nullable NSString *)authCode
                                 error:(NSError **)error;

+ (nullable NSArray<NSString *> *)listVersionsSyncForAppID:(int64_t)appID
                                                     error:(NSError **)error;

/* Resolve display versions ("4.9.6") for external version IDs via the Go
 * engine (reads each IPA's Info.plist — the download API's metadata string
 * can be stale). Returns externalID -> @{displayVersion, releaseDate?}
 * for the IDs that resolved; missing IDs are simply absent. */
+ (nullable NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *)resolveVersionsSyncForAppID:(int64_t)appID
                                                                                                  externalIDs:(NSArray<NSString *> *)externalIDs
                                                                                                          error:(NSError **)error;

+ (nullable NSString *)downloadSyncForAppID:(int64_t)appID
                          externalVersionID:(NSString *)externalVersionID
                                 outputPath:(NSString *)outputPath
                                      error:(NSError **)error;

/* Async wrappers. Progress fraction is currently indeterminate (-1) while the
 * Go download runs: poll the output file to show a determinate value via the
 * progress block if desired. */
+ (void)loginWithEmail:(NSString *)email
              password:(NSString *)password
              authCode:(nullable NSString *)authCode
            completion:(void (^)(IRAccount *_Nullable account, NSError *_Nullable error))completion;


+ (void)downloadForAppID:(int64_t)appID
       externalVersionID:(NSString *)externalVersionID
              outputPath:(NSString *)outputPath
                progress:(nullable void (^)(double fraction, int64_t downloadedBytes))progress
              completion:(void (^)(NSString *_Nullable path, NSError *_Nullable error))completion;

@end

NS_ASSUME_NONNULL_END

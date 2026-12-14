#import <Foundation/Foundation.h>
#import "IRModels.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, IRAuthErrorCode) {
    IRAuthErrorNeedsAuthCode = 100,
    IRAuthErrorSAPRequired = 101,
    IRAuthErrorBadCredentials = 102,
    IRAuthErrorServer = 103,
    IRAuthErrorMalformed = 104,
};

/*
 * Explicit email/password sign-in against MZFinance authenticate, used only
 * when the device has no usable App Store account. The preferred path is the
 * device's own Store session (IRDevice, via SSAccountStore).
 *
 * Modern Apple login also expects anisette (AMD) headers generated on-device
 * and, in the newest flow, a SAP action signature. This client asks AOSKit
 * for anisette data when it is available and reports the server's exact
 * challenge (e.g. X-Apple-AMD-Action) instead of guessing when it is not.
 */
@interface IRAuthClient : NSObject

+ (nullable IRAccount *)savedAccount;
+ (void)saveAccount:(IRAccount *)account;
+ (void)clearSavedAccount;

/* Saved sign-in credentials (Apple ID + password), kept in the Keychain
 * separately from the session token so the form can be prefilled after an
 * app restart, a 2FA retry, or a sign-out — no retyping. Sign-out clears
 * the session (token/DSID/Go state) but deliberately KEEPS these, per
 * product request; use clearSavedCredentials to wipe them explicitly.
 * The one-time 2FA code is never stored. Returns @{email,password}
 * (either may be absent). Main-thread safe (in-memory cache). */
+ (NSDictionary<NSString *, NSString *> *)savedCredentials;
+ (void)saveCredentialsEmail:(nullable NSString *)email password:(nullable NSString *)password;
+ (void)clearSavedCredentials;

/* Anisette headers from AOSKit when loadable; empty dictionary otherwise. */
+ (NSDictionary<NSString *, NSString *> *)anisetteHeaders;

+ (void)loginWithEmail:(NSString *)email
              password:(NSString *)password
             authCode:(nullable NSString *)authCode
           completion:(void (^)(IRAccount *_Nullable account, NSError *_Nullable error))completion;

@end

NS_ASSUME_NONNULL_END

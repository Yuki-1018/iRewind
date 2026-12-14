#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/*
 * Every Apple-owned URL and literal lives here. When Apple reshuffles the Store
 * protocol, this file is the blast radius: the client code below it only knows
 * "post a plist to the private endpoint" and "read songList".
 */

extern NSString *const IRStoreUserAgent;
extern NSString *const IRDefaultStoreFront;


extern NSString *const IRPrivateStoreHost;
extern NSString *const IRAuthenticatePath;
extern NSString *const IRDownloadProductPath;
extern NSString *const IRPurchasePath;

/* OTA manifest generation (not Apple-owned): api.palera.in/genPlist returns
 * a software-package manifest plist over trusted HTTPS for
 * ?bundleid=&name=&version=&fetchurl= — the semi-local OTA pattern used by
 * Feather/ForgeSign. The IPA itself is served from this device's loopback
 * server; only install metadata + the loopback URL are sent. */
extern NSString *const IRPaleraPlistBaseURL;

/* Bulk display-version sources (see IRVersionHistory.h). */
extern NSString *const IRVersionHistoryBaseURL;
extern NSString *const IRProductPageBaseURL;

extern NSString *const IRFailurePasswordTokenExpired;
extern NSString *const IRFailureSignInRequired;
extern NSString *const IRFailureLicenseNotFound;
extern NSString *const IRFailureLicenseAlreadyExists;

NS_ASSUME_NONNULL_END

#import <Foundation/Foundation.h>
#import "IRModels.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, IRStoreErrorCode) {
    IRStoreErrorLicenseRequired = 1,
    IRStoreErrorSessionExpired = 2,
    IRStoreErrorMalformedResponse = 3,
    IRStoreErrorStoreMessage = 4,
    IRStoreErrorPurchaseFailed = 5,
    IRStoreErrorNotOwned = 6,
    IRStoreErrorNoURL = 7,
};

typedef void (^IRAppsHandler)(NSArray<IRAppInfo *> *_Nullable apps, NSError *_Nullable error);
typedef void (^IRVersionsHandler)(NSArray<IRVersionInfo *> *_Nullable versions, NSError *_Nullable error);
typedef void (^IRVersionHandler)(IRVersionInfo *_Nullable version, NSError *_Nullable error);
typedef void (^IRPathHandler)(NSString *_Nullable path, NSError *_Nullable error);

@interface IRStoreClient : NSObject

- (instancetype)initWithAccount:(IRAccount *)account;
@property (nonatomic, strong) IRAccount *account;

- (void)search:(NSString *)term completion:(IRAppsHandler)completion;
- (void)lookupBundleID:(NSString *)bundleID completion:(IRAppsHandler)completion;
- (void)listVersionsForApp:(IRAppInfo *)app completion:(IRVersionsHandler)completion;
/* As above, but completion fires as soon as the authoritative Apple
 * list is ready (display versions may still be filling in), and
 * bulkFill fires on the main queue once the bulk display-version
 * mapping has been applied to the same version objects. List
 * completeness never waits on the bulk sources. */
- (void)listVersionsForApp:(IRAppInfo *)app
                completion:(IRVersionsHandler)completion
                  bulkFill:(nullable void (^)(NSUInteger filled, NSUInteger unresolved))bulkFill;
- (void)resolveVersion:(IRVersionInfo *)version
                forApp:(IRAppInfo *)app
            completion:(IRVersionHandler)completion;
/* Resolve display versions for many versions in parallel (bounded
 * concurrency, results cached per external ID for the session);
 * perVersion fires on the main queue as each row resolves. */
- (void)resolveVersions:(NSArray<IRVersionInfo *> *)versions
                 forApp:(IRAppInfo *)app
             perVersion:(nullable void (^)(IRVersionInfo *version))perVersion
             completion:(nullable void (^)(void))completion;
- (void)downloadApp:(IRAppInfo *)app
            version:(IRVersionInfo *)version
           progress:(void (^_Nullable)(double fraction, int64_t downloadedBytes))progress
         completion:(IRPathHandler)completion;

/* Stop queued batch display-version resolves (in-flight chunk finishes;
 * results already resolved stay cached). */
- (void)cancelResolves;

- (void)cancel;

@end

NS_ASSUME_NONNULL_END

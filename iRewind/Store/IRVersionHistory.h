#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/*
 * Bulk display-version lookup.
 *
 * The authoritative version list (every externalVersionId Apple will
 * serve for the account) still comes from MZFinance / the Go engine in
 * IRStoreClient. Neither source carries the human display version
 * ("4.9.6") for the whole list, and resolving it per version means one
 * signed product request + IPA Info.plist range-read per row through the
 * serialized Go bridge — minutes for apps with hundreds of versions.
 *
 * This client fetches the externalID -> display-version mapping for the
 * whole app in two parallel unauthenticated requests:
 *
 *   1. Bilin history API (third party): every recorded version with its
 *      bundle_version + external_identifier. This is the only source
 *      that pairs the two for the full history; Apple publishes no such
 *      endpoint (iTunes Lookup carries only the current version).
 *   2. App Store product page (Apple web): the ~25 most recent versions
 *      with exact release dates, plus the current externalVersionId.
 *      Used to attach exact dates and to cover a just-released version
 *      the history upstream has not recorded yet.
 *
 * The result only ever *fills in* display strings for IDs already in
 * the authoritative list. IDs missing from the mapping keep the old
 * per-version resolve path, so list completeness never depends on
 * these sources.
 */
@interface IRVersionHistory : NSObject

/* externalID (NSString) -> @{ @"display": NSString,
 *                             @"release": NSString (yyyy-MM-dd, optional) }
 * Completion fires on a background queue with an empty dictionary when
 * both sources fail (never an error: bulk fill is best-effort). */
+ (void)fetchDisplayVersionsForAppID:(int64_t)appID
                             country:(NSString *)country
                          completion:(void (^)(NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *byExternalID))completion;

@end

NS_ASSUME_NONNULL_END

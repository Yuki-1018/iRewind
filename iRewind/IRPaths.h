#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface IRPaths : NSObject

+ (void)prepare;
+ (NSString *)documents;
+ (NSString *)downloads;
+ (NSString *)decrypted;
+ (NSString *)helpers;
+ (NSString *)work;
/* Decrypt-helper bundles only: <helper>.app/EmbeddedTarget/ in this
 * app's own bundle — the location fairplayd can read. */
+ (NSString *)embeddedTargetRoot;
+ (BOOL)isHelperMode;

@end

NS_ASSUME_NONNULL_END

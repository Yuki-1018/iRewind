#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface IRHTTPResult : NSObject
@property (nonatomic) NSInteger status;
@property (nonatomic, copy) NSData *body;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *headers;
@end

@interface IRHTTP : NSObject

+ (void)send:(NSURLRequest *)request
  completion:(void (^)(IRHTTPResult *_Nullable result, NSError *_Nullable error))completion;

/* Blocking helper. Must not be called on the main thread. */
+ (nullable IRHTTPResult *)sendSync:(NSURLRequest *)request error:(NSError **)error;

+ (nullable id)propertyList:(NSData *)data error:(NSError **)error;
+ (nullable id)json:(NSData *)data error:(NSError **)error;

+ (NSURLSession *)session;

@end

NS_ASSUME_NONNULL_END

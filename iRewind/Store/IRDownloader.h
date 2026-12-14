#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface IRDownloader : NSObject

+ (instancetype)downloadURL:(NSURL *)url
                     toPath:(NSString *)path
                   progress:(void (^_Nullable)(int64_t written, int64_t expected))progress
                 completion:(void (^)(NSError *_Nullable error))completion;

- (void)cancel;

@end

NS_ASSUME_NONNULL_END

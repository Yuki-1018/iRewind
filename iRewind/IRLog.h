#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface IRLog : NSObject

+ (void)append:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
+ (NSString *)logPath;
+ (NSArray<NSString *> *)tail:(NSUInteger)lines;
+ (void)clear;

@end

#define IRLogf(...) [IRLog append:__VA_ARGS__]

NS_ASSUME_NONNULL_END

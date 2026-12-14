#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface IRArchive : NSObject

+ (BOOL)extractZipAtPath:(NSString *)zipPath
             toDirectory:(NSString *)directory
                   error:(NSError **)error;

+ (BOOL)createZipFromDirectory:(NSString *)directory
                        atPath:(NSString *)zipPath
                         error:(NSError **)error;


@end

NS_ASSUME_NONNULL_END

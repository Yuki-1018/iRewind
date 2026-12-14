#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface IRAccount : NSObject

@property (nonatomic, copy) NSString *email;
@property (nonatomic, copy) NSString *dsid;
@property (nonatomic, copy) NSString *passwordToken;
@property (nonatomic, copy) NSString *storeFront;
@property (nonatomic) BOOL active;

+ (nullable instancetype)accountFromStoreProxy:(id)proxy;

@end

@interface IRAppInfo : NSObject

@property (nonatomic) int64_t adamID;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *iconURL;
@property (nonatomic) double price;

+ (nullable instancetype)appFromLookup:(NSDictionary *)json;

@end

@interface IRVersionInfo : NSObject

@property (nonatomic, copy) NSString *externalID;
@property (nonatomic, copy) NSString *displayVersion;
@property (nonatomic, copy) NSString *releaseDate;

@end

@interface IRDecryptReport : NSObject

@property (nonatomic) BOOL success;
@property (nonatomic) NSUInteger decrypted;
@property (nonatomic) NSUInteger plain;
@property (nonatomic) NSUInteger failed;
@property (nonatomic, copy) NSArray<NSString *> *failures;
@property (nonatomic, copy) NSArray<NSString *> *lines;
@property (nonatomic, copy) NSString *outputPath;

@end

NS_ASSUME_NONNULL_END

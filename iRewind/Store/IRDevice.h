#import <Foundation/Foundation.h>
#import "IRModels.h"

NS_ASSUME_NONNULL_BEGIN

@interface IRDevice : NSObject

/* 12 uppercase hex characters, the GUID the Store expects on download requests. */
+ (NSString *)guid;

/* Accounts already signed in to this device's App Store, via StoreServices. */
+ (NSArray<IRAccount *> *)storeAccounts;
+ (nullable IRAccount *)activeAccount;

+ (NSString *)normalizedStoreFront:(NSString *)storeFront;
+ (NSString *)countryCode;

@end

NS_ASSUME_NONNULL_END

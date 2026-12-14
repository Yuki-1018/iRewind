#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/*
 * Outcome of an install attempt. `method` is @"spi" (LSApplicationWorkspace),
 * @"ota" (itms-services manifest handed to the system), or @"" when nothing
 * was launched. For OTA, `launched` means the system accepted the handoff;
 * installation itself is performed by iOS outside this app, so `installed`
 * can only be asserted for the SPI path.
 */
@interface IRInstallReport : NSObject

@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *method;
@property (nonatomic) BOOL launched;
@property (nonatomic) BOOL installed;
@property (nonatomic, copy, nullable) NSString *errorMessage;
@property (nonatomic, copy, nullable) NSString *outputPath;
@property (nonatomic, copy) NSArray<NSString *> *logLines;

@end

NS_ASSUME_NONNULL_END

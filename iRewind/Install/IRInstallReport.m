#import "IRInstallReport.h"

@implementation IRInstallReport

- (instancetype)init {
    self = [super init];
    if (self) {
        _bundleID = @"";
        _title = @"";
        _version = @"";
        _method = @"";
        _logLines = @[];
    }
    return self;
}

@end

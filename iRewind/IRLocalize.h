#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/* Keys are looked up in the active .lproj; an unknown key falls back to itself. */
NSString *IRLocalized(NSString *key);

NSString *IRCurrentLanguage(void);
void IRSetLanguage(NSString *language); /* @"system" or a bundled .lproj code (en, ja, zh-Hans, ...) */
NSArray<NSDictionary<NSString *, NSString *> *> *IRLanguageChoices(void);

NS_ASSUME_NONNULL_END

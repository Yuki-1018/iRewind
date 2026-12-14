#import "IRLocalize.h"

static NSString *const IRLanguageKey = @"IRLanguage";
static NSBundle *gActiveBundle;
static NSString *gActiveCode;

static NSBundle *IRBundleForCode(NSString *code) {
    NSString *path = [NSBundle.mainBundle pathForResource:code ofType:@"lproj"];
    if (!path) return NSBundle.mainBundle;
    NSBundle *b = [NSBundle bundleWithPath:path];
    return b ?: NSBundle.mainBundle;
}

/* Map a device preferred-language tag to a bundled .lproj code.
 * zh-Hant-* (TW/HK/MO) and zh-Hans-* are distinct bundles; generic zh and
 * pt-* fall back to the dominant variant (zh-Hans / pt-BR). */
static NSString *IRSupportedCodeForPreferredLanguage(NSString *preferred) {
    if (!preferred.length) return @"en";
    if ([preferred hasPrefix:@"zh-Hant"]) return @"zh-Hant";
    if ([preferred hasPrefix:@"zh"]) return @"zh-Hans";
    if ([preferred hasPrefix:@"pt"]) return @"pt-BR";
    for (NSString *code in @[@"en", @"ja", @"ko", @"es", @"ru", @"vi", @"ar"]) {
        if ([preferred hasPrefix:code]) return code;
    }
    return nil;
}

NSString *IRCurrentLanguage(void) {
    NSString *stored = [NSUserDefaults.standardUserDefaults stringForKey:IRLanguageKey];
    if (stored.length && ![stored isEqualToString:@"system"]) return stored;
    for (NSString *preferred in NSLocale.preferredLanguages) {
        NSString *code = IRSupportedCodeForPreferredLanguage(preferred);
        if (code) return code;
    }
    return @"en";
}

void IRSetLanguage(NSString *language) {
    [NSUserDefaults.standardUserDefaults setObject:language ?: @"system" forKey:IRLanguageKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    gActiveBundle = nil;
    gActiveCode = nil;
}

NSArray<NSDictionary<NSString *, NSString *> *> *IRLanguageChoices(void) {
    return @[
        @{@"code": @"system", @"title": IRLocalized(@"language.system")},
        @{@"code": @"en", @"title": @"English"},
        @{@"code": @"ja", @"title": @"日本語"},
        @{@"code": @"zh-Hans", @"title": @"简体中文"},
        @{@"code": @"zh-Hant", @"title": @"繁體中文"},
        @{@"code": @"ko", @"title": @"한국어"},
        @{@"code": @"es", @"title": @"Español"},
        @{@"code": @"pt-BR", @"title": @"Português"},
        @{@"code": @"ru", @"title": @"Русский"},
        @{@"code": @"vi", @"title": @"Tiếng Việt"},
        @{@"code": @"ar", @"title": @"العربية"},
    ];
}

NSString *IRLocalized(NSString *key) {
    NSString *code = IRCurrentLanguage();
    if (!gActiveBundle || ![gActiveCode isEqualToString:code]) {
        gActiveBundle = IRBundleForCode(code);
        gActiveCode = code;
    }
    return [gActiveBundle localizedStringForKey:key value:key table:@"Localizable"];
}

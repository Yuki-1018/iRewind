#import "IRAppDelegate.h"
#import "IRFilesViewController.h"
#import "IRHelperModeViewController.h"
#import "IRHomeViewController.h"
#import "IRAuthClient.h"
#import "IRDevice.h"
#import "IRGoBridge.h"
#import "IRPaths.h"
#import "IRLog.h"
#import "IRLocalize.h"
#import "IRSettingsViewController.h"
#import "IRStoreViewController.h"
#import "IRUIHelpers.h"

@implementation IRAppDelegate

/* App-wide visual identity: indigo accent only. Bar backgrounds are
 * left to the system so navigation/tab bars adopt Liquid Glass on
 * iOS 26+ (custom UIBarAppearance backgrounds suppress it). */
- (void)applyAppearance {
    UITabBar.appearance.tintColor = IRBrandTintColor();
}

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)options {
    [self applyAppearance];
    [IRPaths prepare];
    /* Surface the Go engine's stdout in the app log
     * (PancakeStore-LE does the same pipe redirect in its app init). */
    [IRGoBridge startCapturingOutput];
    /* Warm the account/session caches OFF the main thread: Settings/Home
     * cell rendering reads the saved account on every layout pass, and a
     * Keychain / SSAccountStore read there is what froze the UI into a
     * Watchdog kill (0x8BADF00D) during sign-in. After this warm-up those
     * reads are pure in-memory clones. */
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        (void)[IRAuthClient savedAccount];
        (void)[IRAuthClient savedCredentials];
        (void)[IRDevice activeAccount];
        (void)[IRGoBridge hasSession];
    });
    [self reloadRoot];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(reloadRoot)
                                                 name:IRReloadRootNotification
                                               object:nil];
    IRLogf(@"iRewind launched (lang=%@)", IRCurrentLanguage());
    return YES;
}

- (void)reloadRoot {
    if (!self.window) {
        self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    }
    self.window.tintColor = IRBrandTintColor();

    /* Helper builds contain only the decrypt-on-launch screen. */
    if ([IRPaths isHelperMode]) {
        UIViewController *helper = [self navWith:[[IRHelperModeViewController alloc] init]
                                           title:IRLocalized(@"helperMode.title")
                                       systemImage:@"lock.open"];
        self.window.rootViewController = helper;
        [self.window makeKeyAndVisible];
        return;
    }

    UIViewController *home = [self navWith:[[IRHomeViewController alloc] init]
                                     title:IRLocalized(@"home.title")
                                 systemImage:@"house"];
    UIViewController *store = [self navWith:[[IRStoreViewController alloc] init]
                                      title:IRLocalized(@"tab.store")
                                 systemImage:@"magnifyingglass"];
    UIViewController *files = [self navWith:[[IRFilesViewController alloc] init]
                                      title:IRLocalized(@"tab.files")
                                 systemImage:@"folder"];
    UIViewController *settings = [self navWith:[[IRSettingsViewController alloc] init]
                                         title:IRLocalized(@"tab.settings")
                                    systemImage:@"gearshape"];

    UITabBarController *tabs = [UITabBarController new];
    tabs.viewControllers = @[home, store, files, settings];
    if (@available(iOS 26.0, *)) {
        /* Long version lists: let the glass tab bar minimize on scroll. */
        tabs.tabBarMinimizeBehavior = UITabBarMinimizeBehaviorOnScrollDown;
    }

    self.window.rootViewController = tabs;
    [self.window makeKeyAndVisible];
}

- (UINavigationController *)navWith:(UIViewController *)vc title:(NSString *)title systemImage:(NSString *)image {
    vc.title = title;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.tabBarItem = [[UITabBarItem alloc] initWithTitle:title
                                                   image:[UIImage systemImageNamed:image]
                                                     tag:0];
    nav.navigationBar.prefersLargeTitles = YES;
    vc.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
    return nav;
}

@end

#import "IRUIHelpers.h"
#import "IRAuthClient.h"
#import "IRDevice.h"
#import "IRLog.h"
#import "MBProgressHUD.h"
#import "IRLocalize.h"

NSString *const IRReloadRootNotification = @"IRReloadRootNotification";

UIColor *IRBrandTintColor(void) {
    return UIColor.systemIndigoColor;
}

IRAccount *IRActiveAccount(void) {
    /* A saved in-app (Go bridge) login is the working session under the current
     * server spec; the device's SSAccount token alone is no longer accepted
     * for version downloads, so prefer the saved account when it has one. */
    IRAccount *saved = [IRAuthClient savedAccount];
    if (saved.passwordToken.length && saved.dsid.length) return saved;
    IRAccount *device = [IRDevice activeAccount];
    if (device.passwordToken.length && device.dsid.length) return device;
    if (saved) return saved;
    return device;
}

BOOL IRHasDeviceAccount(void) {
    return [IRDevice activeAccount] != nil;
}

void IRShowAlert(UIViewController *vc, NSString *title, NSString *message) {
    if (!vc) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *a = [UIAlertController alertControllerWithTitle:title
                                                                  message:message
                                                           preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [vc presentViewController:a animated:YES completion:nil];
    });
}

void IRShowError(UIViewController *vc, NSError *error) {
    IRShowAlert(vc, IRLocalized(@"common.error"),
                error.localizedDescription ?: IRLocalized(@"common.error"));
}

void IRShareFile(UIViewController *vc, NSString *path) {
    if (!vc || !path.length) return;
    NSURL *url = [NSURL fileURLWithPath:path];
    UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[url]
                                                                     applicationActivities:nil];
    sheet.popoverPresentationController.sourceView = vc.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(vc.view.bounds), CGRectGetMidY(vc.view.bounds), 1, 1);
    [vc presentViewController:sheet animated:YES completion:nil];
}

/* Loading UI is MBProgressHUD (vendored in ThirdParty/). The IRShowLoading /
 * IRUpdateLoading / IRShowProgress / IRHideLoading surface is kept so existing
 * call sites need no changes; show is idempotent via HUDForView:. */

void IRShowLoading(UIView *view, NSString *message) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!view) return;
        MBProgressHUD *hud = [MBProgressHUD HUDForView:view] ?: [MBProgressHUD showHUDAddedTo:view animated:YES];
        hud.mode = MBProgressHUDModeIndeterminate;
        hud.label.text = message;
        hud.detailsLabel.text = nil;
        hud.label.numberOfLines = 2;
        [hud showAnimated:YES];
    });
}

void IRUpdateLoading(UIView *view, NSString *message) {
    dispatch_async(dispatch_get_main_queue(), ^{
        MBProgressHUD *hud = [MBProgressHUD HUDForView:view];
        if (!hud) { IRShowLoading(view, message); return; }
        hud.mode = MBProgressHUDModeIndeterminate;
        hud.label.text = message;
        hud.detailsLabel.text = nil;
    });
}

void IRShowProgress(UIView *view, NSString *message, double fraction) {
    /* A negative fraction means "unknown total" (e.g. the Go bridge download):
     * show the indeterminate spinner instead of a stuck 0% bar. */
    if (fraction < 0) { IRUpdateLoading(view, message); return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!view) return;
        MBProgressHUD *hud = [MBProgressHUD HUDForView:view] ?: [MBProgressHUD showHUDAddedTo:view animated:YES];
        hud.mode = MBProgressHUDModeDeterminate;
        hud.label.numberOfLines = 2;
        hud.label.text = message;
        hud.detailsLabel.text = nil;
        hud.progress = (float)MAX(0.0, MIN(1.0, fraction));
        [hud showAnimated:YES];
    });
}

void IRHideLoading(UIView *view) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!view) return;
        [MBProgressHUD hideHUDForView:view animated:YES];
    });
}

static NSMutableDictionary<NSString *, UIImage *> *gArtwork;
static NSMutableDictionary<NSString *, NSMutableArray *> *gArtworkWaiters;

static id IRArtworkLock(void) {
    static id lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

UIImage *IRArtworkForURL(NSString *url) {
    if (!url.length) return nil;
    @synchronized (IRArtworkLock()) {
        if (!gArtwork) gArtwork = [NSMutableDictionary dictionary];
        return gArtwork[url];
    }
}

void IRLoadArtwork(NSString *url, void (^completion)(UIImage *)) {
    if (!url.length) { if (completion) completion(nil); return; }
    UIImage *cached = IRArtworkForURL(url);
    if (cached) { if (completion) completion(cached); return; }
    @synchronized (IRArtworkLock()) {
        if (!gArtwork) gArtwork = [NSMutableDictionary dictionary];
        if (!gArtworkWaiters) gArtworkWaiters = [NSMutableDictionary dictionary];
        NSMutableArray *waiters = gArtworkWaiters[url];
        if (!waiters) { waiters = [NSMutableArray array]; gArtworkWaiters[url] = waiters; }
        if (completion) [waiters addObject:completion];
        if (waiters.count > 1) return;
    }
    NSURL *u = [NSURL URLWithString:url];
    if (!u) return;
    [[[NSURLSession sharedSession] dataTaskWithURL:u
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            UIImage *image = data ? [UIImage imageWithData:data] : nil;
            NSMutableArray *waiters = nil;
            @synchronized (IRArtworkLock()) {
                if (image) gArtwork[url] = image;
                waiters = [gArtworkWaiters[url] copy];
                [gArtworkWaiters removeObjectForKey:url];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                for (void (^block)(UIImage *) in waiters) block(image);
            });
        }] resume];
}

CGFloat IRStatusBarTopPadding(UIView *view) {
    UIWindowScene *scene = (UIWindowScene *)view.window.windowScene;
    return scene.statusBarManager.statusBarFrame.size.height;
}

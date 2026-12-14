#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "IRModels.h"

NS_ASSUME_NONNULL_BEGIN

extern NSString *const IRReloadRootNotification;

/* App-wide accent color (navigation/tab/search actions). */
UIColor *IRBrandTintColor(void);

/* Device App Store account if present, else the saved manual account. */
IRAccount *_Nullable IRActiveAccount(void);
BOOL IRHasDeviceAccount(void);

void IRShowAlert(UIViewController *vc, NSString *title, NSString *message);
void IRShowError(UIViewController *vc, NSError *error);
void IRShareFile(UIViewController *vc, NSString *path);

/* Modal spinner overlay pinned to a view. Pair show/hide on the same view. */
void IRShowLoading(UIView *view, NSString *message);
void IRUpdateLoading(UIView *view, NSString *message);
void IRShowProgress(UIView *view, NSString *message, double fraction);
void IRHideLoading(UIView *view);

/* Tiny artwork cache (URL -> image). */
UIImage *_Nullable IRArtworkForURL(NSString *url);
void IRLoadArtwork(NSString *url, void (^completion)(UIImage *image));

CGFloat IRStatusBarTopPadding(UIView *view);

NS_ASSUME_NONNULL_END

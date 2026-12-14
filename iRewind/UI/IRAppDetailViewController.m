#import "IRAppDetailViewController.h"
#import "IRHelperBuilder.h"
#import "IRInstaller.h"
#import "IRLog.h"
#import "IRLocalize.h"
#import "IRPaths.h"
#import "IRStoreClient.h"
#import "IRUIHelpers.h"

typedef NS_ENUM(NSInteger, IRVersionAction) {
    IRVersionActionDownload = 0,
    IRVersionActionInstall = 1,
    IRVersionActionHelper = 2,
};

@interface IRAppDetailViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) IRAppInfo *app;
@property (nonatomic, strong) IRStoreClient *client;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) NSArray<IRVersionInfo *> *versions;
@property (nonatomic, strong) NSMutableDictionary<NSString *, IRVersionInfo *> *resolving;
@property (nonatomic) BOOL working;
@property (nonatomic) NSUInteger resolveGeneration;
@property (nonatomic, strong) NSMutableArray<IRVersionInfo *> *pendingResolveQueue;
@property (nonatomic) BOOL resolveDrainScheduled;
@property (nonatomic) BOOL bulkFillDone;
@property (nonatomic) BOOL resolveStarted;
@end

static NSString *IRDownloadedSizeText(int64_t bytes) {
    return [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleFile];
}

@implementation IRAppDetailViewController

- (instancetype)initWithApp:(IRAppInfo *)app {
    self = [super init];
    if (self) {
        _app = app;
        _versions = @[];
        _resolving = [NSMutableDictionary dictionary];
        _pendingResolveQueue = [NSMutableArray array];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.app.name.length ? self.app.name : IRLocalized(@"versions.title");
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.view.tintColor = IRBrandTintColor();

    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.backgroundColor = UIColor.clearColor;
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.table];
    [NSLayoutConstraint activateConstraints:@[
        [self.table.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    UIBarButtonItem *cancel = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                                            target:self
                                                                            action:@selector(cancelWork)];
    self.navigationItem.rightBarButtonItem = cancel;

    IRAccount *account = IRActiveAccount();
    if (!account) {
        IRShowAlert(self, IRLocalized(@"store.noAccountTitle"), IRLocalized(@"store.noAccountMessage"));
        return;
    }
    self.client = [[IRStoreClient alloc] initWithAccount:account];
    IRShowLoading(self.view, IRLocalized(@"versions.loading"));
    __weak typeof(self) weak = self;
    [self.client listVersionsForApp:self.app
                         completion:^(NSArray<IRVersionInfo *> *versions, NSError *error) {
        typeof(self) self2 = weak;
        IRHideLoading(self2.view);
        if (error) {
            IRShowAlert(self2, IRLocalized(@"versions.failed"), error.localizedDescription);
            return;
        }
        self2.versions = versions ?: @[];
        /* Newest-first list: row 0 is the current version, whose human
         * string the public lookup already gave us — no round-trip. */
        if (self2.versions.count && self2.app.version.length
            && !self2.versions.firstObject.displayVersion.length) {
            self2.versions.firstObject.displayVersion = self2.app.version;
        }
        [self2.table reloadData];
        IRLogf(@"versions for %@ (%@/ %@): %lu", self2.app.bundleID,
               versions.firstObject.externalID ?: @"", versions.lastObject.externalID ?: @"",
               (unsigned long)self2.versions.count);
        /* Display versions bulk-fill in the background (bulkFill below);
         * per-version resolves wait for it so they only cover gaps and
         * never compete with a download for the serialized Go bridge.
         * If the bulk sources hang, start anyway after a grace period. */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            typeof(self) self3 = weak;
            if (self3 && !self3.bulkFillDone && !self3.resolveStarted) {
                IRLogf(@"versions: bulk fill still pending; allowing scroll resolves");
                self3.resolveStarted = YES;
            }
        });
    } bulkFill:^(NSUInteger filled, NSUInteger unresolved) {
        typeof(self) self2 = weak;
        if (!self2) return;
        self2.bulkFillDone = YES;
        if (self2.table.window) [self2.table reloadData];
        /* No eager per-version resolves: gap rows (bulk mapping misses)
         * resolve only when scrolled into view or tapped. Eager batches
         * occupied the serialized Go bridge for seconds and delayed
         * download start behind them. */
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    /* Leaving the page stops queued resolves (an in-flight Go chunk may
     * finish and cache its results, but no new chunks start and stale
     * callbacks are dropped via the generation check). */
    self.resolveGeneration++;
    self.resolveDrainScheduled = NO;
    [self.pendingResolveQueue removeAllObjects];
    [self.client cancelResolves];
}

- (void)cancelWork {
    [self.client cancel];
    self.working = NO;
    IRHideLoading(self.view);
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.versions.count) return;
    IRVersionInfo *v = self.versions[indexPath.row];
    if (!self.bulkFillDone && !self.resolveStarted) return;
    if (v.displayVersion.length || self.resolving[v.externalID]) return;
    self.resolving[v.externalID] = v;
    [self.pendingResolveQueue addObject:v];
    [self scheduleResolveDrain];
}

/* Coalesce scroll-triggered resolves: one bridge call per version paid a
 * full session restore + bag fetch each (~5s on device), so a fast scroll
 * queued a long tail of single resolves. Debounce into chunked batches
 * (the Go batch amortizes restore across 12 versions). */
- (void)scheduleResolveDrain {
    if (self.resolveDrainScheduled) return;
    self.resolveDrainScheduled = YES;
    __weak typeof(self) weak = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) self2 = weak;
        self2.resolveDrainScheduled = NO;
        if (self2) [self2 drainResolveQueue];
    });
}

- (void)drainResolveQueue {
    if (!self.pendingResolveQueue.count) return;
    NSArray<IRVersionInfo *> *batch = [self.pendingResolveQueue copy];
    [self.pendingResolveQueue removeAllObjects];
    if (batch.count > 8) {
        [self.pendingResolveQueue addObjectsFromArray:[batch subarrayWithRange:NSMakeRange(8, batch.count - 8)]];
        batch = [batch subarrayWithRange:NSMakeRange(0, 8)];
        [self scheduleResolveDrain];
    }
    NSUInteger generation = self.resolveGeneration;
    __weak typeof(self) weak = self;
    [self.client resolveVersions:batch
                          forApp:self.app
                      perVersion:^(IRVersionInfo *resolved) {
                          typeof(self) self2 = weak;
                          if (!self2 || generation != self2.resolveGeneration) return;
                          [self2.resolving removeObjectForKey:resolved.externalID];
                          NSUInteger row = [self2.versions indexOfObject:resolved];
                          if (row != NSNotFound && self2.table.window) {
                              [self2.table reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:(NSInteger)row inSection:0]]
                                                 withRowAnimation:UITableViewRowAnimationNone];
                          }
                      }
                      completion:^{
                          typeof(self) self2 = weak;
                          if (!self2) return;
                          for (IRVersionInfo *v in batch) {
                              if (!v.displayVersion.length) [self2.resolving removeObjectForKey:v.externalID];
                          }
                          if (generation == self2.resolveGeneration && self2.table.window) {
                              [self2.table reloadData];
                          }
                          if (self2.pendingResolveQueue.count) [self2 scheduleResolveDrain];
                      }];
}

#pragma mark - UITableView

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return [NSString stringWithFormat:@"%@\n%@", self.app.bundleID ?: @"", IRLocalized(@"versions.tapHint")];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.versions.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"IRVersionCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    IRVersionInfo *v = self.versions[indexPath.row];
    /* Both forms, always: human display version ("v4.9.6") plus the
     * internal externalVersionId, until the display string resolves. */
    cell.textLabel.text = v.displayVersion.length
        ? [NSString stringWithFormat:@"v%@ (%@)", v.displayVersion, v.externalID]
        : v.externalID;
    NSMutableString *detail = [NSMutableString string];
    if (v.releaseDate.length) [detail appendString:v.releaseDate];
    if (self.resolving[v.externalID]) {
        if (detail.length) [detail appendString:@" · "];
        [detail appendString:@"…"];
    }
    cell.detailTextLabel.text = detail.length ? detail : nil;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.working) return;
    IRVersionInfo *v = self.versions[indexPath.row];
    /* Resolve the human version string once, then offer actions. */
    if (!v.displayVersion.length && self.resolving[v.externalID] == nil) {
        self.resolving[v.externalID] = v;
        __weak typeof(self) weak = self;
        [self.client resolveVersion:v forApp:self.app completion:^(IRVersionInfo *resolved, NSError *error) {
            typeof(self) self2 = weak;
            [self2.resolving removeObjectForKey:v.externalID];
            [self2.table reloadData];
            if (!error && resolved) [self2 showActionsForVersion:resolved];
            else [self2 showActionsForVersion:v];
        }];
        return;
    }
    [self showActionsForVersion:v];
}

- (void)showActionsForVersion:(IRVersionInfo *)version {
    NSString *label = version.displayVersion.length
        ? [NSString stringWithFormat:@"v%@ (%@)", version.displayVersion, version.externalID]
        : version.externalID;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:label
                                                                   message:IRLocalized(@"versions.tapHint")
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:IRLocalized(@"versions.downloadOnly") style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) { [self runVersion:version action:IRVersionActionDownload]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:IRLocalized(@"versions.downloadInstall") style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) { [self runVersion:version action:IRVersionActionInstall]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:IRLocalized(@"versions.makeHelper") style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) { [self runVersion:version action:IRVersionActionHelper]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:IRLocalized(@"common.cancel") style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2.0, self.view.bounds.size.height / 2.0, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)runVersion:(IRVersionInfo *)version action:(IRVersionAction)action {
    if (self.working) return;
    self.working = YES;
    /* The Go bridge is serialized: queued display-version resolves
     * would otherwise delay the download start by whole chunks.
     * Cancel them; gaps resolve again on the next visit/scroll. */
    self.resolveGeneration++;
    self.resolveDrainScheduled = NO;
    [self.pendingResolveQueue removeAllObjects];
    [self.resolving removeAllObjects];
    [self.client cancelResolves];
    NSString *display = version.displayVersion.length ? version.displayVersion : version.externalID;
    IRShowProgress(self.view, [NSString stringWithFormat:IRLocalized(@"detail.downloading"), display], 0);
    __weak typeof(self) weak = self;
    [self.client downloadApp:self.app
                    version:version
                   progress:^(double fraction, int64_t bytes) {
                       typeof(self) self2 = weak;
                       NSString *msg = [NSString stringWithFormat:IRLocalized(@"detail.downloading"), display];
                       if (bytes > 0) {
                           NSString *size = IRDownloadedSizeText(bytes);
                           msg = fraction >= 0
                               ? [msg stringByAppendingFormat:@" (%@ · %ld%%)", size, (long)lround(fraction * 100.0)]
                               : [msg stringByAppendingFormat:@" (%@)", size];
                       }
                       IRShowProgress(self2.view, msg, fraction);
                   }
                 completion:^(NSString *path, NSError *error) {
                     typeof(self) self2 = weak;
                     self2.working = NO;
                     if (error || !path.length) {
                         IRHideLoading(self2.view);
                         IRShowAlert(self2, IRLocalized(@"detail.downloaded"), error.localizedDescription ?: @"download failed");
                         IRLogf(@"download failed: %@", error.localizedDescription);
                         if (error && error.code == IRStoreErrorSessionExpired) {
                             IRShowAlert(self2, IRLocalized(@"store.sessionExpired"), @"");
                         }
                         return;
                     }
                     IRLogf(@"downloaded %@ -> %@", display, path);
                     if (action == IRVersionActionDownload) {
                         IRHideLoading(self2.view);
                         UIAlertController *a = [UIAlertController alertControllerWithTitle:IRLocalized(@"detail.downloaded")
                                                                                    message:path
                                                                             preferredStyle:UIAlertControllerStyleAlert];
                         [a addAction:[UIAlertAction actionWithTitle:IRLocalized(@"common.share") style:UIAlertActionStyleDefault
                                                              handler:^(UIAlertAction *x) { IRShareFile(self2, path); }]];
                         [a addAction:[UIAlertAction actionWithTitle:IRLocalized(@"common.ok") style:UIAlertActionStyleDefault handler:nil]];
                         [self2 presentViewController:a animated:YES completion:nil];
                     } else if (action == IRVersionActionInstall) {
                         [self2 installIPA:path];
                     } else if (action == IRVersionActionHelper) {
                         [self2 makeHelperForIPA:path];
                     }
                 }];
}

- (void)installIPA:(NSString *)path {
    IRUpdateLoading(self.view, IRLocalized(@"detail.installStarting"));
    __weak typeof(self) weak = self;
    [IRInstaller installIPAAtPath:path
                       bundleID:self.app.bundleID
                          title:self.app.name
                        version:self.app.version
                     completion:^(IRInstallReport *report) {
                         typeof(self) self2 = weak;
                         self2.working = NO;
                         IRHideLoading(self2.view);
                         for (NSString *line in report.logLines) IRLogf(@"install: %@", line);
                         NSString *msg;
                         if (report.installed) {
                             msg = IRLocalized(@"detail.installDone");
                         } else if (report.launched) {
                             msg = IRLocalized(@"detail.installLaunched");
                         } else {
                             msg = IRLocalized(@"detail.installFailed");
                         }
                         if (report.errorMessage.length) {
                             msg = [msg stringByAppendingFormat:@"\n\n%@", report.errorMessage];
                         }
                         IRShowAlert(self2, msg.length ? IRLocalized(@"common.done") : IRLocalized(@"detail.installFailed"), msg);
                     }];
}

- (void)makeHelperForIPA:(NSString *)path {
    IRUpdateLoading(self.view, IRLocalized(@"helper.extract"));
    __weak typeof(self) weak = self;
    [IRHelperBuilder buildHelperForIPAAtPath:path
                                    progress:^(NSString *status) {
                                        typeof(self) self2 = weak;
                                        if (self2) IRUpdateLoading(self2.view, status);
                                    }
                                  completion:^(NSString *helperIPA, NSError *error) {
                                      typeof(self) self2 = weak;
                                      if (!self2) return;
                                      self2.working = NO;
                                      IRHideLoading(self2.view);
                                      if (error || !helperIPA.length) {
                                          IRShowAlert(self2, IRLocalized(@"detail.decryptFailed"),
                                                      error.localizedDescription ?: @"");
                                          return;
                                      }
                                      UIAlertController *a = [UIAlertController alertControllerWithTitle:IRLocalized(@"helperGuide.title")
                                                                                                 message:IRLocalized(@"helperGuide.steps")
                                                                                          preferredStyle:UIAlertControllerStyleAlert];
                                      [a addAction:[UIAlertAction actionWithTitle:IRLocalized(@"helperGuide.share") style:UIAlertActionStyleDefault
                                                                           handler:^(UIAlertAction *x) { IRShareFile(self2, helperIPA); }]];
                                      [a addAction:[UIAlertAction actionWithTitle:IRLocalized(@"common.ok") style:UIAlertActionStyleDefault handler:nil]];
                                      [self2 presentViewController:a animated:YES completion:nil];
                                  }];
}

@end

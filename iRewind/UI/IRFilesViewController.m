#import "IRFilesViewController.h"
#import "IRHelperBuilder.h"
#import "IRInstaller.h"
#import "IRLog.h"
#import "IRLocalize.h"
#import "IRPaths.h"
#import "IRUIHelpers.h"


@interface IRFilesViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) NSArray<NSString *> *downloadFiles;
@property (nonatomic, strong) NSArray<NSString *> *helperFiles;
@property (nonatomic) BOOL working;
@end

static NSString *IRFileSize(NSString *path) {
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    return [NSByteCountFormatter stringFromByteCount:(int64_t)size
                                           countStyle:NSByteCountFormatterCountStyleFile];
}

@implementation IRFilesViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = IRLocalized(@"files.title");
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

    self.downloadFiles = @[];
    self.helperFiles = @[];

    [self reloadFiles];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadFiles];
}

- (NSArray<NSString *> *)ipaFilesIn:(NSString *)dir {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if ([name.pathExtension caseInsensitiveCompare:@"ipa"] == NSOrderedSame) {
            [out addObject:[dir stringByAppendingPathComponent:name]];
        }
    }
    return [out sortedArrayUsingSelector:@selector(compare:)];
}

- (void)reloadFiles {
    self.downloadFiles = [self ipaFilesIn:[IRPaths downloads]];
    self.helperFiles = [self ipaFilesIn:[IRPaths helpers]];
    [self.table reloadData];
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? IRLocalized(@"files.downloads") : IRLocalized(@"files.helpers");
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    /* What a helper is and why it exists (decrypted IPAs themselves live
     * in Documents/Decrypted, browsable in the Files app). */
    return section == 1 ? IRLocalized(@"files.helpersInfo") : nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return MAX(1, (NSInteger)self.downloadFiles.count);
    return MAX(1, (NSInteger)self.helperFiles.count);
}

- (NSArray<NSString *> *)filesForSection:(NSInteger)section {
    return section == 0 ? self.downloadFiles : self.helperFiles;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"IRFileCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
        cell.textLabel.numberOfLines = 0;
        cell.detailTextLabel.numberOfLines = 0;
    }
    NSArray<NSString *> *files = [self filesForSection:indexPath.section];
    if (files.count == 0) {
        cell.textLabel.text = indexPath.section == 1 ? IRLocalized(@"files.noHelpers") : IRLocalized(@"files.noIPA");
        cell.detailTextLabel.text = @"";
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    NSString *path = files[indexPath.row];
    cell.textLabel.text = path.lastPathComponent;
    cell.detailTextLabel.text = IRFileSize(path);
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSArray<NSString *> *files = [self filesForSection:indexPath.section];
    if (files.count == 0 || indexPath.row >= (NSInteger)files.count || self.working) return;
    NSString *path = files[indexPath.row];
    BOOL isHelper = indexPath.section == 1;

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:path.lastPathComponent
                                                                   message:IRFileSize(path)
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    if (!isHelper) {
        [sheet addAction:[UIAlertAction actionWithTitle:IRLocalized(@"common.install") style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *a) { [self installFile:path]; }]];
    }
    if (!isHelper) {
        [sheet addAction:[UIAlertAction actionWithTitle:IRLocalized(@"files.makeHelper") style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *a) { [self makeHelperForFile:path]; }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:IRLocalized(@"common.share") style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) { IRShareFile(self, path); }]];
    [sheet addAction:[UIAlertAction actionWithTitle:IRLocalized(@"common.delete") style:UIAlertActionStyleDestructive
                                             handler:^(UIAlertAction *a) {
                                                 [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
                                                 [self reloadFiles];
                                                 IRShowAlert(self, IRLocalized(@"files.deleted"), @"");
                                             }]];
    [sheet addAction:[UIAlertAction actionWithTitle:IRLocalized(@"common.cancel") style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2.0, self.view.bounds.size.height / 2.0, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)makeHelperForFile:(NSString *)path {
    if (self.working) return;
    self.working = YES;
    IRShowLoading(self.view, IRLocalized(@"helper.extract"));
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
                                      [self2 reloadFiles];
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

- (void)installFile:(NSString *)path {
    self.working = YES;
    IRShowLoading(self.view, IRLocalized(@"detail.installStarting"));
    __weak typeof(self) weak = self;
    [IRInstaller installIPAAtPath:path completion:^(IRInstallReport *report) {
        typeof(self) self2 = weak;
        self2.working = NO;
        IRHideLoading(self2.view);
        for (NSString *line in report.logLines) IRLogf(@"install: %@", line);
        NSString *msg = report.installed ? IRLocalized(@"detail.installDone")
            : report.launched ? IRLocalized(@"detail.installLaunched") : IRLocalized(@"detail.installFailed");
        if (report.errorMessage.length) msg = [msg stringByAppendingFormat:@"\n\n%@", report.errorMessage];
        IRShowAlert(self2, IRLocalized(@"common.done"), msg);
    }];
}

@end

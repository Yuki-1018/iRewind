#import "IRStoreViewController.h"
#import "IRAppDetailViewController.h"
#import "IRLocalize.h"
#import "IRLog.h"
#import "IRModels.h"
#import "IRStoreClient.h"
#import "IRUIHelpers.h"

@interface IRStoreViewController () <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UITextField *field;
@property (nonatomic, strong) NSArray<IRAppInfo *> *apps;
@property (nonatomic, strong) IRStoreClient *client;
@end

@implementation IRStoreViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.view.tintColor = IRBrandTintColor();
    self.apps = @[];

    /* Fixed search panel pinned above the table (AutoLayout stacks only —
     * the old frame-based tableHeaderView rendered as a stray bar whose
     * contents did not resize with the view). */
    self.field = [[UITextField alloc] init];
    self.field.placeholder = IRLocalized(@"search.placeholder");
    self.field.borderStyle = UITextBorderStyleRoundedRect;
    self.field.clearButtonMode = UITextFieldViewModeWhileEditing;
    self.field.returnKeyType = UIReturnKeySearch;
    self.field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.field.autocorrectionType = UITextAutocorrectionTypeNo;
    self.field.delegate = self;
    self.field.translatesAutoresizingMaskIntoConstraints = NO;
    [self.field.heightAnchor constraintEqualToConstant:40].active = YES;

    UIButton *searchBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [searchBtn setTitle:IRLocalized(@"search.button") forState:UIControlStateNormal];
    searchBtn.backgroundColor = IRBrandTintColor();
    [searchBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    searchBtn.layer.cornerRadius = 10;
    searchBtn.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    [searchBtn addTarget:self action:@selector(doSearch) forControlEvents:UIControlEventTouchUpInside];
    [searchBtn.heightAnchor constraintEqualToConstant:40].active = YES;

    UIButton *lookupBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [lookupBtn setTitle:IRLocalized(@"search.lookupBundle") forState:UIControlStateNormal];
    lookupBtn.layer.cornerRadius = 10;
    lookupBtn.layer.borderWidth = 1.0;
    lookupBtn.layer.borderColor = IRBrandTintColor().CGColor;
    lookupBtn.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    [lookupBtn addTarget:self action:@selector(doLookup) forControlEvents:UIControlEventTouchUpInside];
    [lookupBtn.heightAnchor constraintEqualToConstant:40].active = YES;

    UIStackView *buttonRow = [[UIStackView alloc] initWithArrangedSubviews:@[searchBtn, lookupBtn]];
    buttonRow.axis = UILayoutConstraintAxisHorizontal;
    buttonRow.distribution = UIStackViewDistributionFillEqually;
    buttonRow.spacing = 12;

    UIStackView *panelStack = [[UIStackView alloc] initWithArrangedSubviews:@[self.field, buttonRow]];
    panelStack.axis = UILayoutConstraintAxisVertical;
    panelStack.spacing = 10;
    panelStack.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *panel = [[UIView alloc] init];
    panel.backgroundColor = UIColor.systemGroupedBackgroundColor;
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:panelStack];
    [self.view addSubview:panel];
    [NSLayoutConstraint activateConstraints:@[
        [panelStack.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:16],
        [panelStack.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-16],
        [panelStack.topAnchor constraintEqualToAnchor:panel.topAnchor constant:12],
        [panelStack.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor constant:-12],
    ]];

    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.backgroundColor = UIColor.clearColor;
    self.table.rowHeight = UITableViewAutomaticDimension;
    self.table.estimatedRowHeight = 72;
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.table];

    [NSLayoutConstraint activateConstraints:@[
        [panel.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [panel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [panel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.table.topAnchor constraintEqualToAnchor:panel.bottomAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    UIBarButtonItem *refresh = [[UIBarButtonItem alloc] initWithTitle:IRLocalized(@"common.refresh")
                                                                style:UIBarButtonItemStylePlain
                                                               target:self
                                                               action:@selector(refreshTapped)];
    self.navigationItem.rightBarButtonItem = refresh;
}

- (void)refreshTapped {
    NSString *term = [self.field.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (term.length) [self doSearch];
}

- (void)doSearch {
    [self.field resignFirstResponder];
    NSString *term = [self.field.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (!term.length) return;
    self.client = [[IRStoreClient alloc] initWithAccount:IRActiveAccount()];
    IRShowLoading(self.view, IRLocalized(@"common.working"));
    __weak typeof(self) weak = self;
    [self.client search:term completion:^(NSArray<IRAppInfo *> *apps, NSError *error) {
        typeof(self) self2 = weak;
        IRHideLoading(self2.view);
        if (error) { IRShowAlert(self2, IRLocalized(@"search.failed"), error.localizedDescription); return; }
        self2.apps = apps ?: @[];
        [self2.table reloadData];
        if (self2.apps.count == 0) IRShowAlert(self2, IRLocalized(@"search.emptyResult"), @"");
    }];
}

- (void)doLookup {
    [self.field resignFirstResponder];
    NSString *bundleID = [self.field.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (!bundleID.length) return;
    self.client = [[IRStoreClient alloc] initWithAccount:IRActiveAccount()];
    IRShowLoading(self.view, IRLocalized(@"common.working"));
    __weak typeof(self) weak = self;
    [self.client lookupBundleID:bundleID completion:^(NSArray<IRAppInfo *> *apps, NSError *error) {
        typeof(self) self2 = weak;
        IRHideLoading(self2.view);
        if (error) { IRShowAlert(self2, IRLocalized(@"search.failed"), error.localizedDescription); return; }
        self2.apps = apps ?: @[];
        [self2.table reloadData];
        if (self2.apps.count == 0) IRShowAlert(self2, IRLocalized(@"search.emptyResult"), @"");
    }];
}

#pragma mark - UITableView

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return IRLocalized(@"search.hint");
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.apps.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"IRAppCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    IRAppInfo *app = self.apps[indexPath.row];
    cell.textLabel.text = app.name.length ? app.name : app.bundleID;
    NSString *price = app.price > 0 ? [NSString stringWithFormat:@"%.2f", app.price] : IRLocalized(@"store.free");
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · v%@ · %@",
                                 app.bundleID, app.version ?: @"?", price];
    UIImage *icon = IRArtworkForURL(app.iconURL);
    cell.imageView.image = icon;
    cell.imageView.contentMode = UIViewContentModeScaleAspectFit;
    if (!icon && app.iconURL.length) {
        __weak UITableViewCell *weakCell = cell;
        IRLoadArtwork(app.iconURL, ^(UIImage *image) {
            UITableViewCell *c = weakCell;
            if (c && image && self.apps[indexPath.row] == app) {
                c.imageView.image = image;
                [c setNeedsLayout];
            }
        });
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    IRAppInfo *app = self.apps[indexPath.row];
    IRAppDetailViewController *detail = [[IRAppDetailViewController alloc] initWithApp:app];
    [self.navigationController pushViewController:detail animated:YES];
}

#pragma mark - UITextFieldDelegate

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self doSearch];
    return YES;
}

@end

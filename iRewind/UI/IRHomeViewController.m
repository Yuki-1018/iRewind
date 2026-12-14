#import "IRHomeViewController.h"
#import "IRAuthClient.h"
#import "IRDevice.h"
#import "IRLocalize.h"
#import "IRUIHelpers.h"

typedef NS_ENUM(NSInteger, IRHomeSection) {
    IRHomeSectionWelcome = 0,
    IRHomeSectionActions = 1,
    IRHomeSectionCount = 2,
};

@interface IRHomeViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@end

@implementation IRHomeViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = IRLocalized(@"home.title");
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.view.tintColor = IRBrandTintColor();

    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.backgroundColor = UIColor.clearColor;
    self.table.rowHeight = UITableViewAutomaticDimension;
    self.table.estimatedRowHeight = 64;
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.table];
    [NSLayoutConstraint activateConstraints:@[
        [self.table.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.table reloadData];
}

#pragma mark - Helpers

- (void)switchToTabAtIndex:(NSInteger)index {
    UITabBarController *tabs = self.tabBarController;
    if (tabs && index < (NSInteger)tabs.viewControllers.count) {
        tabs.selectedIndex = index;
    }
}

/* Tab order is fixed by IRAppDelegate: Home, Store, Files, Settings. */
- (void)goStore { [self switchToTabAtIndex:1]; }
- (void)goFiles { [self switchToTabAtIndex:2]; }
- (void)goSettings { [self switchToTabAtIndex:3]; }

- (NSString *)accountStatusText {
    /* Match Settings: the saved in-app login is the working session. */
    IRAccount *saved = [IRAuthClient savedAccount];
    if (saved.passwordToken.length && saved.dsid.length) {
        return [NSString stringWithFormat:IRLocalized(@"home.accountSaved"), saved.email.length ? saved.email : @"Apple ID"];
    }
    IRAccount *device = [IRDevice activeAccount];
    if (device.passwordToken.length && device.dsid.length) {
        return [NSString stringWithFormat:IRLocalized(@"home.accountDevice"), device.email.length ? device.email : @"Apple ID"];
    }
    return IRLocalized(@"home.accountNone");
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return IRHomeSectionCount;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case IRHomeSectionWelcome: return IRLocalized(@"home.accountTitle");
        case IRHomeSectionActions: return IRLocalized(@"home.welcome");
        default: return nil;
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case IRHomeSectionWelcome: return 1;
        case IRHomeSectionActions: return 3;
        default: return 0;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"IRHomeCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
        cell.textLabel.numberOfLines = 0;
        cell.detailTextLabel.numberOfLines = 0;
    }
    /* Reset per-row state: reused cells otherwise leak the previous row's
     * headline font / image tint / detail text into unrelated rows. */
    cell.imageView.image = nil;
    cell.imageView.tintColor = IRBrandTintColor();
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.text = nil;
    cell.detailTextLabel.numberOfLines = 0;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    switch (indexPath.section) {
        case IRHomeSectionWelcome: {
            cell.textLabel.text = IRLocalized(@"home.accountTitle");
            cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
            cell.detailTextLabel.text = [self accountStatusText];
            cell.imageView.image = [UIImage systemImageNamed:@"person.crop.circle"];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            break;
        }
        case IRHomeSectionActions: {
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.imageView.tintColor = IRBrandTintColor();
            switch (indexPath.row) {
                case 0:
                    cell.textLabel.text = IRLocalized(@"home.downgrade");
                    cell.detailTextLabel.text = IRLocalized(@"home.downgradeDesc");
                    cell.imageView.image = [UIImage systemImageNamed:@"arrow.down.circle"];
                    break;
                case 1:
                    cell.textLabel.text = IRLocalized(@"home.makeHelper");
                    cell.detailTextLabel.text = IRLocalized(@"home.makeHelperDesc");
                    cell.imageView.image = [UIImage systemImageNamed:@"wrench.and.screwdriver"];
                    break;
                default:
                    cell.textLabel.text = IRLocalized(@"home.accountTitle");
                    cell.detailTextLabel.text = [self accountStatusText];
                    cell.imageView.image = [UIImage systemImageNamed:@"person.crop.circle"];
                    break;
            }
            break;
        }
        default:
            break;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == IRHomeSectionWelcome) {
        [self goSettings];
        return;
    }
    if (indexPath.section != IRHomeSectionActions) return;
    switch (indexPath.row) {
        case 0: [self goStore]; break;
        case 1: [self goFiles]; break;
        default: [self goSettings]; break;
    }
}

@end

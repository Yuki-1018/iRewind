#import "IRSettingsViewController.h"
#import "IRAuthClient.h"
#import "IRLocalize.h"
#import "IRLog.h"
#import "IRUIHelpers.h"

/* Sections: 0 Account (status), 1 Sign in form (signed out) or a single
 * sign-out row (signed in), 2 Language, 3 Misc (log). Footers are
 * plain titleForFooter text — no custom footer views — so nothing can
 * render as a stray floating bar. */
typedef NS_ENUM(NSInteger, IRSettingsSection) {
    IRSettingsSectionAccount = 0,
    IRSettingsSectionSignIn = 1,
    IRSettingsSectionLanguage = 2,
    IRSettingsSectionMisc = 3,
    IRSettingsSectionCount = 4,
};

/* Rows inside the SignIn section while signed OUT (the form). While
 * signed IN the section has a single row (sign out, row 0) instead. */
typedef NS_ENUM(NSInteger, IRSignInRow) {
    IRSignInRowEmail = 0,
    IRSignInRowPassword = 1,
    IRSignInRowAuthCode = 2,
    IRSignInRowAction = 3,
};

static const NSInteger IRSettingsActionLabelTag = 2001;

@interface IRSettingsViewController () <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UITextField *emailField;
@property (nonatomic, strong) UITextField *passwordField;
@property (nonatomic, strong) UITextField *authCodeField;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) NSTimer *signInTimer;
@property (nonatomic, strong, nullable) NSDate *signInStartedAt;
@property (nonatomic) NSInteger signInGeneration;
@property (nonatomic) BOOL signingIn;
@end

@interface IRTextViewController : UIViewController
@property (nonatomic, copy) NSString *bodyText;
@property (nonatomic, copy, nullable) NSString *sharePath;
@end

@implementation IRTextViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UITextView *tv = [[UITextView alloc] init];
    tv.text = self.bodyText;
    tv.font = [UIFont fontWithName:@"Menlo" size:13] ?: [UIFont systemFontOfSize:14];
    tv.editable = NO;
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:tv];
    [NSLayoutConstraint activateConstraints:@[
        [tv.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [tv.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];
    if (self.sharePath.length) {
        UIBarButtonItem *share = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                                                                                target:self
                                                                                action:@selector(shareLog)];
        UIBarButtonItem *clear = [[UIBarButtonItem alloc] initWithTitle:IRLocalized(@"common.clear") style:UIBarButtonItemStylePlain
                                                                  target:self action:@selector(clearLog)];
        self.navigationItem.rightBarButtonItems = @[clear, share];
    }
}

- (void)shareLog { IRShareFile(self, self.sharePath); }

- (void)clearLog {
    [IRLog clear];
    for (UIView *v in self.view.subviews) {
        if ([v isKindOfClass:UITextView.class]) ((UITextView *)v).text = @"";
    }
}

@end

@implementation IRSettingsViewController

- (void)dealloc {
    [_signInTimer invalidate];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = IRLocalized(@"tab.settings");
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.view.tintColor = IRBrandTintColor();

    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    self.table.rowHeight = UITableViewAutomaticDimension;
    self.table.estimatedRowHeight = 48;
    self.table.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
    [self.view addSubview:self.table];
    [NSLayoutConstraint activateConstraints:@[
        [self.table.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    self.emailField = [self makeField:NO keyboard:UIKeyboardTypeEmailAddress returnKey:UIReturnKeyNext
                          placeholder:IRLocalized(@"settings.email")];
    self.passwordField = [self makeField:YES keyboard:UIKeyboardTypeDefault returnKey:UIReturnKeyNext
                               placeholder:IRLocalized(@"settings.password")];
    self.authCodeField = [self makeField:NO keyboard:UIKeyboardTypeNumberPad returnKey:UIReturnKeyDone
                               placeholder:IRLocalized(@"settings.authCode")];
    [self prefillSavedCredentials];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.hidesWhenStopped = YES;
    self.spinner.color = IRBrandTintColor();

}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self prefillSavedCredentials];
    [self.table reloadData];
}

/* Fill email/password from the Keychain-saved credentials (never
 * overwrites text the user is currently editing/typing). */
- (void)prefillSavedCredentials {
    NSDictionary<NSString *, NSString *> *creds = [IRAuthClient savedCredentials];
    if (creds[@"email"].length && self.emailField.text.length == 0) {
        self.emailField.text = creds[@"email"];
    }
    if (creds[@"password"].length && self.passwordField.text.length == 0) {
        self.passwordField.text = creds[@"password"];
    }
}

- (UITextField *)makeField:(BOOL)secure keyboard:(UIKeyboardType)keyboard returnKey:(UIReturnKeyType)returnKey placeholder:(NSString *)placeholder {
    UITextField *f = [[UITextField alloc] init];
    f.placeholder = placeholder;
    f.accessibilityLabel = placeholder;
    f.secureTextEntry = secure;
    f.keyboardType = keyboard;
    f.returnKeyType = returnKey;
    f.autocapitalizationType = UITextAutocapitalizationTypeNone;
    f.autocorrectionType = UITextAutocorrectionTypeNo;
    f.clearButtonMode = UITextFieldViewModeWhileEditing;
    f.font = [UIFont systemFontOfSize:16];
    f.textAlignment = NSTextAlignmentLeft;
    f.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
    f.tintColor = IRBrandTintColor();
    f.delegate = self;
    return f;
}

#pragma mark - Account state

/* Only a saved in-app login counts as "signed in" here (that is the session
 * the download flows use). The device's own App Store sign-in alone must not
 * make a Sign out button appear. savedAccount already requires both a token
 * and a DSID. */
- (nullable IRAccount *)signedInAccount {
    IRAccount *saved = [IRAuthClient savedAccount];
    if (saved.passwordToken.length && saved.dsid.length) return saved;
    return nil;
}

#pragma mark - Sign in / out

/* Action-sheet language picker (a segmented control no longer fits the
 * 11 choices); the current choice is checkmarked by title prefix. */
- (void)presentLanguagePicker {
    NSString *current = [[NSUserDefaults standardUserDefaults] stringForKey:@"IRLanguage"] ?: @"system";
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:IRLocalized(@"settings.language")
                                                                    message:nil
                                                             preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSDictionary *choice in IRLanguageChoices()) {
        NSString *code = choice[@"code"] ?: @"system";
        NSString *title = choice[@"title"] ?: code;
        if ([code isEqualToString:current]) title = [@"✓ " stringByAppendingString:title];
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
                                                    IRSetLanguage(code);
                                                    [[NSNotificationCenter defaultCenter] postNotificationName:IRReloadRootNotification object:nil];
                                                }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:IRLocalized(@"common.cancel") style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2.0, self.view.bounds.size.height / 2.0, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (NSString *)clockText {
    if (!self.signInStartedAt) return @"0:00";
    NSInteger total = (NSInteger)[[NSDate date] timeIntervalSinceDate:self.signInStartedAt];
    if (total < 0) total = 0;
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

- (NSIndexPath *)actionIndexPath {
    return [NSIndexPath indexPathForRow:IRSignInRowAction inSection:IRSettingsSectionSignIn];
}

/* Refreshes only the action row's elapsed-clock text once per second.
 * No engine logs are streamed into the button (they belong in
 * Settings → Log). Everything the reload touches is main-thread safe
 * and non-blocking (savedAccount is an in-memory cache) — never the Go
 * bridge lock held across the multi-minute login call. */
- (void)tickSignIn {
    if (!self.signingIn) return;
    if (!self.table.window) return;
    [self.table reloadRowsAtIndexPaths:@[[self actionIndexPath]] withRowAnimation:UITableViewRowAnimationNone];
}

/* Cancelling is instant in the UI: the generation guard makes the eventual
 * (possibly very late) completion a no-op in this screen. No modal HUD is
 * shown during sign-in, so the Cancel row is always tappable. */
- (void)cancelSignIn {
    if (!self.signingIn) return;
    [self.signInTimer invalidate];
    self.signInTimer = nil;
    self.signingIn = NO;
    self.signInGeneration += 1;
    self.signInStartedAt = nil;
    [self.spinner stopAnimating];
    IRLogf(@"auth: sign-in cancelled by user");
    [self.table reloadData];
}

- (void)signInTapped {
    if (self.signingIn) {
        [self cancelSignIn];
        return;
    }
    NSString *email = [self.emailField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSString *password = self.passwordField.text ?: @"";
    NSString *code = self.authCodeField.text ?: @"";
    if (!email.length || !password.length) {
        IRShowAlert(self, IRLocalized(@"auth.badCredentials"), @"");
        return;
    }

    self.signingIn = YES;
    self.signInGeneration += 1;
    NSInteger generation = self.signInGeneration;
    self.signInStartedAt = [NSDate date];
    [self.emailField resignFirstResponder];
    [self.passwordField resignFirstResponder];
    [self.authCodeField resignFirstResponder];
    [self.table reloadData];
    [self.signInTimer invalidate];
    self.signInTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                         target:self
                                                       selector:@selector(tickSignIn)
                                                       userInfo:nil
                                                        repeats:YES];

    __weak typeof(self) weak = self;
    [IRAuthClient loginWithEmail:email password:password authCode:code
                    completion:^(IRAccount *account, NSError *error) {
                        typeof(self) self2 = weak;
                        if (!self2) return;
                        if (generation != self2.signInGeneration) {
                            IRLogf(@"auth: ignoring stale sign-in completion (gen %ld != %ld)",
                                   (long)generation, (long)self2.signInGeneration);
                            return;
                        }
                        [self2.signInTimer invalidate];
                        self2.signInTimer = nil;
                        self2.signingIn = NO;
                        self2.signInStartedAt = nil;
                        [self2.spinner stopAnimating];
                        self2.authCodeField.text = @"";
                        [self2.table reloadData];
                        if (account) {
                            IRShowAlert(self2, IRLocalized(@"settings.signedIn"), account.email);
                        } else {
                            BOOL needsCode = error && error.code == IRAuthErrorNeedsAuthCode;
                            IRShowAlert(self2,
                                        needsCode ? IRLocalized(@"settings.authCode") : IRLocalized(@"common.error"),
                                        error.localizedDescription ?: @"");
                            if (needsCode) {
                                NSIndexPath *codePath = [NSIndexPath indexPathForRow:IRSignInRowAuthCode
                                                                           inSection:IRSettingsSectionSignIn];
                                [self2.table scrollToRowAtIndexPath:codePath
                                                   atScrollPosition:UITableViewScrollPositionMiddle
                                                           animated:YES];
                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                                               dispatch_get_main_queue(), ^{
                                                   [self2.authCodeField becomeFirstResponder];
                                               });
                            }
                        }
                    }];
}

- (void)signOut {
    if (!self.signedInAccount) return;
    [IRAuthClient clearSavedAccount];
    self.authCodeField.text = @"";
    /* Credentials stay saved (Keychain): restore them into the now
     * visible form so the next sign-in needs no retyping. */
    self.emailField.text = @"";
    self.passwordField.text = @"";
    [self prefillSavedCredentials];
    [self.table reloadData];
}

#pragma mark - Cells

/* Full-width input: placeholder carries the label, so long localized
 * labels can never squeeze the field or break the layout. */
- (UITableViewCell *)inputCellReusing:(NSString *)reuseId field:(UITextField *)field {
    UITableViewCell *cell = [self.table dequeueReusableCellWithIdentifier:reuseId];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuseId];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        field.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.contentView addSubview:field];
        [NSLayoutConstraint activateConstraints:@[
            [field.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [field.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
            [field.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
            [field.heightAnchor constraintEqualToConstant:40],
        ]];
    }
    field.enabled = !self.signingIn;
    return cell;
}

/* Centered spinner + label stack. No accessoryView (that rendered as a
 * stray bar at the cell's edge and clashed with the centered title). */
- (UITableViewCell *)actionCell {
    static NSString *reuse = @"IRSettingsActionCell";
    UITableViewCell *cell = [self.table dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuse];

        UILabel *lab = [[UILabel alloc] init];
        lab.tag = IRSettingsActionLabelTag;
        lab.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        lab.textAlignment = NSTextAlignmentCenter;

        self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
        UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.spinner, lab]];
        stack.axis = UILayoutConstraintAxisHorizontal;
        stack.alignment = UIStackViewAlignmentCenter;
        stack.spacing = 8;
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.contentView addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.centerXAnchor constraintEqualToAnchor:cell.contentView.centerXAnchor],
            [stack.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
            [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [stack.trailingAnchor constraintLessThanOrEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        ]];
    }
    UILabel *lab = [cell.contentView viewWithTag:IRSettingsActionLabelTag];
    lab.numberOfLines = 1;
    if (self.signingIn) {
        /* Plain cancel affordance + elapsed clock. No log streaming into
         * the button; engine progress lives in Settings → Log. */
        lab.text = [NSString stringWithFormat:@"%@ (%@)",
                    IRLocalized(@"settings.cancelSignIn"), [self clockText]];
        lab.textColor = UIColor.systemRedColor;
        [self.spinner startAnimating];
    } else {
        lab.text = IRLocalized(@"settings.signIn");
        lab.textColor = IRBrandTintColor();
        [self.spinner stopAnimating];
    }
    return cell;
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return IRSettingsSectionCount;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case IRSettingsSectionAccount: return IRLocalized(@"settings.account");
        /* Signed in: the SignIn section is just the sign-out row — no
         * "Sign in" header over it. */
        case IRSettingsSectionSignIn:
            return (self.signedInAccount && !self.signingIn) ? nil : IRLocalized(@"settings.signIn");
        case IRSettingsSectionLanguage: return IRLocalized(@"settings.language");
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case IRSettingsSectionSignIn:
            return (self.signedInAccount && !self.signingIn) ? nil : IRLocalized(@"settings.signInNote");
        case IRSettingsSectionLanguage: return IRLocalized(@"settings.languageNote");
        default: return nil;
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case IRSettingsSectionAccount: return 1;
        /* Signed in: the whole form (email/password/code/button) is gone;
         * only the sign-out row remains. Signing in always starts from
         * the signed-out form, so signingIn implies not signed in here. */
        case IRSettingsSectionSignIn:
            return (self.signedInAccount && !self.signingIn) ? 1 : 4;
        case IRSettingsSectionLanguage: return 1;
        default: return 1;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    switch (indexPath.section) {
        case IRSettingsSectionAccount: {
            static NSString *reuse = @"IRSettingsAccountCell";
            UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
            if (!cell) {
                cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                cell.accessoryType = UITableViewCellAccessoryNone;
            }
            IRAccount *saved = self.signedInAccount;
            if (!saved) {
                cell.imageView.image = nil;
                cell.textLabel.text = IRLocalized(@"settings.noAccount");
                cell.textLabel.textColor = UIColor.secondaryLabelColor;
                cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
                cell.detailTextLabel.text = nil;
            } else {
                cell.imageView.image = [UIImage systemImageNamed:@"person.crop.circle.fill"];
                cell.imageView.tintColor = IRBrandTintColor();
                cell.imageView.contentMode = UIViewContentModeScaleAspectFit;
                cell.textLabel.text = saved.email.length ? saved.email : @"Apple ID";
                cell.textLabel.textColor = UIColor.labelColor;
                cell.detailTextLabel.text = [NSString stringWithFormat:@"DSID %@ · %@",
                                             saved.dsid ?: @"", saved.storeFront ?: @""];
            }
            return cell;
        }
        case IRSettingsSectionSignIn: {
            /* Signed in: single sign-out row, no sign-in form at all. */
            if (self.signedInAccount && !self.signingIn) {
                static NSString *reuse = @"IRSettingsSignOutCell";
                UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
                if (!cell) {
                    cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuse];
                    cell.textLabel.textAlignment = NSTextAlignmentCenter;
                    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
                }
                cell.textLabel.text = IRLocalized(@"settings.signOut");
                cell.textLabel.textColor = UIColor.systemRedColor;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                return cell;
            }
            switch (indexPath.row) {
                case IRSignInRowEmail:
                    return [self inputCellReusing:@"IRSettingsEmailCell" field:self.emailField];
                case IRSignInRowPassword:
                    return [self inputCellReusing:@"IRSettingsPasswordCell" field:self.passwordField];
                case IRSignInRowAuthCode:
                    return [self inputCellReusing:@"IRSettingsAuthCodeCell" field:self.authCodeField];
                case IRSignInRowAction:
                default:
                    return [self actionCell];
            }
        }
        case IRSettingsSectionLanguage: {
            static NSString *reuse = @"IRSettingsLanguageCell";
            UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
            if (!cell) {
                cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuse];
            }
            NSString *current = [[NSUserDefaults standardUserDefaults] stringForKey:@"IRLanguage"] ?: @"system";
            NSString *title = current;
            for (NSDictionary *choice in IRLanguageChoices()) {
                if ([choice[@"code"] isEqualToString:current]) {
                    title = choice[@"title"] ?: current;
                    break;
                }
            }
            cell.textLabel.text = title;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            return cell;
        }
        default: {
            static NSString *reuse = @"IRSettingsMiscCell";
            UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
            if (!cell) {
                cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuse];
            }
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
            cell.textLabel.textColor = UIColor.labelColor;
            cell.textLabel.text = IRLocalized(@"settings.viewLog");
            return cell;
        }
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == IRSettingsSectionLanguage) {
        [self presentLanguagePicker];
        return;
    }
    if (indexPath.section == IRSettingsSectionSignIn) {
        if (self.signedInAccount && !self.signingIn) {
            [self signOut];
            return;
        }
        switch (indexPath.row) {
            case IRSignInRowEmail: [self.emailField becomeFirstResponder]; break;
            case IRSignInRowPassword: [self.passwordField becomeFirstResponder]; break;
            case IRSignInRowAuthCode: [self.authCodeField becomeFirstResponder]; break;
            case IRSignInRowAction: [self signInTapped]; break;
            default: break;
        }
    } else if (indexPath.section == IRSettingsSectionMisc) {
        IRTextViewController *vc = [IRTextViewController new];
        vc.title = IRLocalized(@"settings.logTitle");
        NSArray<NSString *> *lines = [IRLog tail:4000];
        vc.bodyText = lines.count ? [lines componentsJoinedByString:@"\n"] : IRLocalized(@"settings.viewLog");
        vc.sharePath = [IRLog logPath];
        [self.navigationController pushViewController:vc animated:YES];
    }
}

#pragma mark - UITextFieldDelegate

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    if (textField == self.emailField) {
        [self.passwordField becomeFirstResponder];
        return NO;
    }
    if (textField == self.passwordField) {
        [self.authCodeField becomeFirstResponder];
        return NO;
    }
    [textField resignFirstResponder];
    return YES;
}

@end

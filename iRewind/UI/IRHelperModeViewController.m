#import "IRHelperModeViewController.h"
#import "IRDecryptor.h"
#import "IRLog.h"
#import "IRLocalize.h"
#import "IRPaths.h"
#import "IRUIHelpers.h"

@interface IRHelperModeViewController ()
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) UIButton *shareButton;
@property (nonatomic, strong) NSString *outputPath;
@property (nonatomic) BOOL started;
@end

@implementation IRHelperModeViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = IRLocalized(@"helperMode.title");
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"lock.open"]];
    icon.tintColor = UIColor.systemBlueColor;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    [icon.widthAnchor constraintEqualToConstant:64].active = YES;
    [icon.heightAnchor constraintEqualToConstant:64].active = YES;

    UILabel *explain = [[UILabel alloc] init];
    explain.text = IRLocalized(@"helperMode.explain");
    explain.numberOfLines = 0;
    explain.textAlignment = NSTextAlignmentCenter;
    explain.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    explain.textColor = UIColor.secondaryLabelColor;
    explain.translatesAutoresizingMaskIntoConstraints = NO;

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;

    self.logView = [[UITextView alloc] init];
    self.logView.editable = NO;
    self.logView.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.logView.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.logView.layer.cornerRadius = 10;
    self.logView.translatesAutoresizingMaskIntoConstraints = NO;
    /* The log absorbs extra vertical space (and shrinks first on small
     * screens / landscape) instead of pushing the button off-screen. */
    [self.logView setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisVertical];
    [self.logView.heightAnchor constraintGreaterThanOrEqualToConstant:150].active = YES;

    self.shareButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.shareButton setTitle:IRLocalized(@"helperMode.shareResult") forState:UIControlStateNormal];
    self.shareButton.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    self.shareButton.backgroundColor = UIColor.systemBlueColor;
    [self.shareButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    self.shareButton.layer.cornerRadius = 12;
    self.shareButton.hidden = YES;
    self.shareButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.shareButton.heightAnchor constraintEqualToConstant:50].active = YES;
    [self.shareButton addTarget:self action:@selector(shareResult) forControlEvents:UIControlEventTouchUpInside];

    /* AutoLayout stack (was fixed frames computed from the initial bounds:
     * the explanation label clipped at 3 lines/72pt, and rotation or a
     * longer localized string pushed views off-screen). The stack hugs the
     * safe area; the hidden share button takes no space until shown. */
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        icon, explain, self.statusLabel, self.logView, self.shareButton,
    ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];

    UILayoutGuide *guide = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:guide.topAnchor constant:24],
        [stack.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor constant:-24],
        [stack.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-16],

        [explain.leadingAnchor constraintEqualToAnchor:stack.leadingAnchor constant:8],
        [explain.trailingAnchor constraintEqualToAnchor:stack.trailingAnchor constant:-8],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:stack.leadingAnchor constant:8],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:stack.trailingAnchor constant:-8],
        [self.logView.leadingAnchor constraintEqualToAnchor:stack.leadingAnchor],
        [self.logView.trailingAnchor constraintEqualToAnchor:stack.trailingAnchor],
        [self.shareButton.leadingAnchor constraintEqualToAnchor:stack.leadingAnchor constant:8],
        [self.shareButton.trailingAnchor constraintEqualToAnchor:stack.trailingAnchor constant:-8],
    ]];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.started) return;
    self.started = YES;
    [self runDecrypt];
}

- (void)appendLog:(NSString *)line {
    NSString *text = self.logView.text.length ? [self.logView.text stringByAppendingString:@"\n"] : @"";
    self.logView.text = [text stringByAppendingString:line];
    NSRange tail = NSMakeRange(self.logView.text.length - 1, 1);
    [self.logView scrollRangeToVisible:tail];
}

- (void)shareResult {
    if (self.outputPath.length) IRShareFile(self, self.outputPath);
}

- (void)runDecrypt {
    self.statusLabel.text = IRLocalized(@"detail.decrypting");
    IRShowLoading(self.view, IRLocalized(@"detail.decrypting"));
    __weak typeof(self) weak = self;
    void (^log)(NSString *) = ^(NSString *line) {
        IRLogf(@"helper: %@", line);
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self2 = weak;
            if (self2) [self2 appendLog:line];
        });
    };
    NSString *root = [IRPaths embeddedTargetRoot];
    if ([root hasPrefix:NSHomeDirectory()]) {
        /* Bundle inside a data container: fairplayd is denied there by
         * System Policy, so every attempt will fail with ENOMEM. Say so in
         * plain language before the (doomed) attempt, not as a bare errno. */
        [self appendLog:IRLocalized(@"helperMode.dataContainerWarn")];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        IRDecryptReport *report = [IRDecryptor decryptEmbeddedTargetAt:root
                                                            toDirectory:[IRPaths decrypted]
                                                                    log:log];
        BOOL verified = report.success && report.outputPath.length
            ? [IRDecryptor verifyIPAAtPath:report.outputPath] : NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self2 = weak;
            if (!self2) return;
            IRHideLoading(self2.view);
            self2.outputPath = report.outputPath;
            if (report.success) {
                self2.statusLabel.text = verified ? IRLocalized(@"detail.verifyOk") : IRLocalized(@"helperMode.doneTitle");
                if (report.outputPath.length) self2.shareButton.hidden = NO;
                [self2 appendLog:report.outputPath ?: @""];
            } else {
                self2.statusLabel.text = IRLocalized(@"helperMode.failedTitle");
                for (NSString *f in report.failures) [self2 appendLog:f];
            }
            NSString *title = report.success ? IRLocalized(@"helperMode.doneTitle") : IRLocalized(@"helperMode.failedTitle");
            UIAlertController *a = [UIAlertController alertControllerWithTitle:title
                                                                       message:verified ? IRLocalized(@"detail.verifyOk") : (report.failures.firstObject ?: @"")
                                                                preferredStyle:UIAlertControllerStyleAlert];
            if (report.outputPath.length) {
                [a addAction:[UIAlertAction actionWithTitle:IRLocalized(@"helperMode.shareResult") style:UIAlertActionStyleDefault
                                                    handler:^(UIAlertAction *x) { [self2 shareResult]; }]];
            }
            [a addAction:[UIAlertAction actionWithTitle:IRLocalized(@"common.ok") style:UIAlertActionStyleDefault handler:nil]];
            [self2 presentViewController:a animated:YES completion:nil];
        });
    });
}

@end

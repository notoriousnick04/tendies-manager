#import "TMDebugViewController.h"
#import "TMClient.h"
#import "TMDiagnosticsReporter.h"
#import "TMTheme.h"

@interface TMDebugViewController ()
@property (nonatomic, strong) TMClient *client;
@property (nonatomic, strong) UISegmentedControl *segments;
@property (nonatomic, strong) UIView *statusCard;
@property (nonatomic, strong) UIImageView *statusDot;
@property (nonatomic, strong) UILabel *statusTitleLabel;
@property (nonatomic, strong) UILabel *statusSubtitleLabel;
@property (nonatomic, strong) UIView *textCard;
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UIBarButtonItem *menuButton;
@property (nonatomic, strong, nullable) NSTimer *pollTimer;
@property (nonatomic, copy) NSString *diagnosticsText;
@property (nonatomic, copy) NSString *daemonSummary;
@property (nonatomic, copy) NSString *tailText;
@property (nonatomic, copy) NSString *bundleText;
@property (nonatomic, assign) BOOL daemonOnline;
@property (nonatomic, assign) BOOL fetching;
@property (nonatomic, assign) NSUInteger tick;
@end

@implementation TMDebugViewController

- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _client = [TMClient sharedClient];
        _diagnosticsText = @"(loading diagnostics…)";
        _daemonSummary = @"Local diagnostics · nothing leaves this device";
        _tailText = @"(loading tendiesd.log…)";
        _bundleText = @"Tap Refresh to collect a full local log bundle.";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Debug";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;

    self.segments = [[UISegmentedControl alloc] initWithItems:@[ @"Live", @"Full Bundle" ]];
    self.segments.translatesAutoresizingMaskIntoConstraints = NO;
    self.segments.selectedSegmentIndex = 0;
    self.segments.selectedSegmentTintColor = [TMTheme accentColor];
    self.segments.backgroundColor = [TMTheme mutedFillColor];
    [self.segments setTitleTextAttributes:@{
        NSForegroundColorAttributeName: UIColor.secondaryLabelColor,
        NSFontAttributeName: [TMTheme roundedFontOfSize:13 weight:UIFontWeightSemibold]
    } forState:UIControlStateNormal];
    [self.segments setTitleTextAttributes:@{
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSFontAttributeName: [TMTheme roundedFontOfSize:13 weight:UIFontWeightSemibold]
    } forState:UIControlStateSelected];
    [self.segments addTarget:self action:@selector(segmentChanged) forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:self.segments];

    // Status card.
    self.statusCard = [[UIView alloc] init];
    self.statusCard.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusCard.backgroundColor = [TMTheme cardColor];
    self.statusCard.layer.cornerRadius = 18.0;
    self.statusCard.layer.cornerCurve = kCACornerCurveContinuous;
    self.statusCard.layer.borderWidth = 0.5;
    self.statusCard.layer.borderColor = [TMTheme cardStrokeColor].CGColor;
    [self.view addSubview:self.statusCard];

    self.statusDot = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"circle.fill"]];
    self.statusDot.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusDot.contentMode = UIViewContentModeScaleAspectFit;
    self.statusDot.tintColor = UIColor.systemOrangeColor;
    [self.statusDot.widthAnchor constraintEqualToConstant:10.0].active = YES;
    [self.statusDot.heightAnchor constraintEqualToConstant:10.0].active = YES;

    self.statusTitleLabel = [[UILabel alloc] init];
    self.statusTitleLabel.font = [TMTheme roundedFontOfSize:15 weight:UIFontWeightSemibold];
    self.statusTitleLabel.textColor = UIColor.labelColor;
    self.statusTitleLabel.text = @"tendiesd · connecting…";

    self.statusSubtitleLabel = [[UILabel alloc] init];
    self.statusSubtitleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    self.statusSubtitleLabel.textColor = UIColor.secondaryLabelColor;
    self.statusSubtitleLabel.numberOfLines = 1;
    self.statusSubtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.statusSubtitleLabel.text = self.daemonSummary;

    UIStackView *statusTextStack = [[UIStackView alloc] initWithArrangedSubviews:@[ self.statusTitleLabel, self.statusSubtitleLabel ]];
    statusTextStack.axis = UILayoutConstraintAxisVertical;
    statusTextStack.alignment = UIStackViewAlignmentLeading;
    statusTextStack.spacing = 2.0;

    UILabel *localBadge = [TMTheme pillLabelWithText:@"LOCAL ONLY"
                                               symbol:@"lock.fill"
                                            textColor:[TMTheme accentColor]
                                      backgroundColor:[[TMTheme accentColor] colorWithAlphaComponent:0.13]];
    localBadge.translatesAutoresizingMaskIntoConstraints = NO;
    [localBadge setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [localBadge setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *statusRow = [[UIStackView alloc] initWithArrangedSubviews:@[ self.statusDot, statusTextStack, localBadge ]];
    statusRow.translatesAutoresizingMaskIntoConstraints = NO;
    statusRow.axis = UILayoutConstraintAxisHorizontal;
    statusRow.alignment = UIStackViewAlignmentCenter;
    statusRow.spacing = 10.0;
    [statusRow setCustomSpacing:8.0 afterView:self.statusDot];
    [self.statusCard addSubview:statusRow];

    [NSLayoutConstraint activateConstraints:@[
        [self.segments.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:4.0],
        [self.segments.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16.0],
        [self.segments.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],
        [self.segments.heightAnchor constraintEqualToConstant:36.0],

        [self.statusCard.topAnchor constraintEqualToAnchor:self.segments.bottomAnchor constant:12.0],
        [self.statusCard.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16.0],
        [self.statusCard.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],

        [statusRow.topAnchor constraintEqualToAnchor:self.statusCard.topAnchor constant:12.0],
        [statusRow.leadingAnchor constraintEqualToAnchor:self.statusCard.leadingAnchor constant:14.0],
        [statusRow.trailingAnchor constraintEqualToAnchor:self.statusCard.trailingAnchor constant:-14.0],
        [statusRow.bottomAnchor constraintEqualToAnchor:self.statusCard.bottomAnchor constant:-12.0]
    ]];

    // Log console card.
    self.textCard = [[UIView alloc] init];
    self.textCard.translatesAutoresizingMaskIntoConstraints = NO;
    self.textCard.backgroundColor = [TMTheme cardColor];
    self.textCard.layer.cornerRadius = 18.0;
    self.textCard.layer.cornerCurve = kCACornerCurveContinuous;
    self.textCard.layer.borderWidth = 0.5;
    self.textCard.layer.borderColor = [TMTheme cardStrokeColor].CGColor;
    [self.view addSubview:self.textCard];

    self.textView = [[UITextView alloc] init];
    self.textView.translatesAutoresizingMaskIntoConstraints = NO;
    self.textView.editable = NO;
    self.textView.selectable = YES;
    self.textView.alwaysBounceVertical = YES;
    self.textView.backgroundColor = UIColor.clearColor;
    self.textView.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightRegular];
    self.textView.textColor = UIColor.labelColor;
    self.textView.textContainerInset = UIEdgeInsetsMake(12, 10, 12, 10);
    self.textView.text = @"Loading…";
    [self.textCard addSubview:self.textView];

    [NSLayoutConstraint activateConstraints:@[
        [self.textCard.topAnchor constraintEqualToAnchor:self.statusCard.bottomAnchor constant:12.0],
        [self.textCard.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16.0],
        [self.textCard.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],
        [self.textCard.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-8.0],

        [self.textView.topAnchor constraintEqualToAnchor:self.textCard.topAnchor constant:2.0],
        [self.textView.leadingAnchor constraintEqualToAnchor:self.textCard.leadingAnchor constant:2.0],
        [self.textView.trailingAnchor constraintEqualToAnchor:self.textCard.trailingAnchor constant:-2.0],
        [self.textView.bottomAnchor constraintEqualToAnchor:self.textCard.bottomAnchor constant:-2.0]
    ]];

    __weak typeof(self) weakSelf = self;
    UIAction *refresh = [UIAction actionWithTitle:@"Refresh"
                                            image:[UIImage systemImageNamed:@"arrow.clockwise"]
                                       identifier:nil
                                          handler:^(UIAction *a) { [weakSelf refreshCurrent]; }];
    UIAction *copy = [UIAction actionWithTitle:@"Copy Shown Text"
                                         image:[UIImage systemImageNamed:@"doc.on.doc"]
                                    identifier:nil
                                       handler:^(UIAction *a) {
        UIPasteboard.generalPasteboard.string = weakSelf.textView.text ?: @"";
    }];
    UIAction *bundle = [UIAction actionWithTitle:@"Collect Full Bundle"
                                           image:[UIImage systemImageNamed:@"shippingbox"]
                                      identifier:nil
                                         handler:^(UIAction *a) { [weakSelf collectBundle]; }];
    self.menuButton = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                                                       menu:[UIMenu menuWithTitle:@"" children:@[ refresh, copy, bundle ]]];
    self.menuButton.accessibilityLabel = @"Debug actions";
    self.navigationItem.rightBarButtonItem = self.menuButton;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self startPolling];
    [self refreshLive];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (void)startPolling {
    [self.pollTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
        TMDebugViewController *self_ = weakSelf;
        if (!self_ || self_.segments.selectedSegmentIndex != 0) return;
        [self_ refreshLive];
    }];
    self.pollTimer.tolerance = 0.4;
}

- (void)segmentChanged {
    [self render];
    if (self.segments.selectedSegmentIndex == 1 && [self.bundleText hasPrefix:@"Tap Refresh"]) {
        [self collectBundle];
    }
}

- (void)refreshCurrent {
    if (self.segments.selectedSegmentIndex == 0) {
        [self fetchDiagnostics:NO];
        [self fetchTail];
    } else {
        [self collectBundle];
    }
}

- (void)refreshLive {
    [self fetchTail];
    if (self.tick % 5 == 0) [self fetchDiagnostics:NO];
    self.tick++;
}

- (void)updateStatusUI {
    self.statusDot.tintColor = self.daemonOnline ? [TMTheme successColor] : UIColor.systemRedColor;
    self.statusTitleLabel.text = self.daemonOnline ? @"tendiesd · online" : @"tendiesd · unreachable";
    self.statusSubtitleLabel.text = self.daemonSummary;
}

- (void)fetchTail {
    if (self.fetching) return;
    self.fetching = YES;
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"logtail", @"lines": @250 } completion:^(NSDictionary *resp, NSError *err) {
        TMDebugViewController *self_ = weakSelf;
        if (!self_) return;
        self_.fetching = NO;
        if (err) {
            self_.daemonOnline = NO;
            self_.tailText = [@"tendiesd.log error: " stringByAppendingString:err.localizedDescription];
        } else if (![resp[@"ok"] boolValue]) {
            self_.daemonOnline = NO;
            NSString *message = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.";
            self_.tailText = [@"tendiesd.log error: " stringByAppendingString:message];
        } else {
            self_.daemonOnline = YES;
            NSString *text = [resp[@"text"] isKindOfClass:NSString.class] ? resp[@"text"] : @"";
            NSString *mtime = [resp[@"mtime"] isKindOfClass:NSString.class] ? resp[@"mtime"] : @"?";
            NSNumber *size = [resp[@"size"] isKindOfClass:NSNumber.class] ? resp[@"size"] : @0;
            NSString *header = [NSString stringWithFormat:@"path: %@  size: %@ B  mtime: %@\n",
                                resp[@"path"] ?: @"?", size, mtime];
            self_.tailText = [header stringByAppendingString:text.length ? text : @"(empty)"];
        }
        [self_ updateStatusUI];
        [self_ render];
    }];
}

- (NSString *)formatDiagnostics:(NSDictionary *)resp {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *version = [resp[@"version"] isKindOfClass:NSString.class] ? resp[@"version"] : @"?";
    NSNumber *schema = [resp[@"manifestSchema"] isKindOfClass:NSNumber.class] ? resp[@"manifestSchema"] : @0;
    NSString *model = [resp[@"deviceModel"] isKindOfClass:NSString.class] ? resp[@"deviceModel"] : @"?";
    NSString *screenClass = [resp[@"screenClass"] isKindOfClass:NSString.class] ? resp[@"screenClass"] : @"?";
    [lines addObject:[NSString stringWithFormat:@"Daemon %@ · schema %@ · %@ · %@", version, schema, model, screenClass]];
    if ([resp[@"pbFound"] boolValue]) {
        [lines addObject:[@"PosterBoard: " stringByAppendingString:resp[@"pbContainer"] ?: @"?"]];
    } else {
        [lines addObject:[@"PosterBoard: not found (" stringByAppendingString:resp[@"pbError"] ?: @"no detail"]];
    }
    NSArray *extensions = [resp[@"extensions"] isKindOfClass:NSArray.class] ? resp[@"extensions"] : @[];
    for (NSDictionary *summary in extensions) {
        if (![summary isKindOfClass:NSDictionary.class]) continue;
        NSString *ext = [summary[@"extension"] isKindOfClass:NSString.class] ? summary[@"extension"] : @"?";
        NSNumber *count = [summary[@"descriptorCount"] isKindOfClass:NSNumber.class] ? summary[@"descriptorCount"] : @0;
        NSArray *ids = [summary[@"numericIDs"] isKindOfClass:NSArray.class] ? summary[@"numericIDs"] : @[];
        [lines addObject:[NSString stringWithFormat:@"%@: %@ desc · IDs %@", ext, count,
                          ids.count ? [ids componentsJoinedByString:@", "] : @"none"]];
    }
    [lines addObject:[NSString stringWithFormat:@"Manifest: %@ packs · %@ entries · %@ live · %@ missing",
                      resp[@"manifestPacks"] ?: @0, resp[@"manifestEntries"] ?: @0,
                      resp[@"liveManagedEntries"] ?: @0, resp[@"missingManagedEntries"] ?: @0]];
    NSArray *warnings = [resp[@"healthWarnings"] isKindOfClass:NSArray.class] ? resp[@"healthWarnings"] : @[];
    if (warnings.count == 0) {
        [lines addObject:@"Health: ok"];
    } else {
        [lines addObject:[NSString stringWithFormat:@"Health warnings: %lu", (unsigned long)warnings.count]];
        for (id warning in warnings) {
            if ([warning isKindOfClass:NSString.class]) [lines addObject:[@"- " stringByAppendingString:warning]];
        }
    }
    [lines addObject:[TMDiagnosticsReporter.sharedReporter statusSummary]];
    return [lines componentsJoinedByString:@"\n"];
}

- (void)fetchDiagnostics:(BOOL)force {
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"diagnostics" } completion:^(NSDictionary *resp, NSError *err) {
        TMDebugViewController *self_ = weakSelf;
        if (!self_) return;
        if (err) {
            self_.diagnosticsText = [@"Diagnostics error: " stringByAppendingString:err.localizedDescription];
        } else if (![resp[@"ok"] boolValue]) {
            NSString *message = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.";
            self_.diagnosticsText = [@"Diagnostics error: " stringByAppendingString:message];
        } else {
            self_.diagnosticsText = [self_ formatDiagnostics:resp];
            NSString *firstLine = [[self_.diagnosticsText componentsSeparatedByString:@"\n"] firstObject];
            if (firstLine.length > 0) self_.daemonSummary = firstLine;
            [self_ updateStatusUI];
        }
        [self_ render];
    }];
}

- (void)collectBundle {
    self.bundleText = @"Collecting local log bundle…";
    [self render];
    __weak typeof(self) weakSelf = self;
    [TMDiagnosticsReporter.sharedReporter collectLogsWithReason:@"debug-tab"
                                                     completion:^(NSString *logText, NSError *error) {
        TMDebugViewController *self_ = weakSelf;
        if (!self_) return;
        if (error || logText.length == 0) {
            self_.bundleText = [@"Could not collect bundle: " stringByAppendingString:(error.localizedDescription ?: @"unknown error")];
        } else {
            self_.bundleText = logText;
        }
        [self_ render];
    }];
}

- (void)render {
    if (self.segments.selectedSegmentIndex == 1) {
        self.textView.text = self.bundleText ?: @"";
        return;
    }
    NSMutableString *out = [NSMutableString string];
    [out appendString:@"=== Diagnostics ===\n"];
    [out appendString:self.diagnosticsText ?: @""];
    [out appendString:@"\n\n=== tendiesd.log (live, 2s refresh) ===\n"];
    [out appendString:self.tailText ?: @""];
    self.textView.text = out;
}

@end

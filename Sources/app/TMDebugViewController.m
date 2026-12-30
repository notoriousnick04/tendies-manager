#import "TMDebugViewController.h"
#import "TMClient.h"
#import "TMDiagnosticsReporter.h"

@interface TMDebugViewController ()
@property (nonatomic, strong) TMClient *client;
@property (nonatomic, strong) UISegmentedControl *segments;
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UIBarButtonItem *menuButton;
@property (nonatomic, strong, nullable) NSTimer *pollTimer;
@property (nonatomic, copy) NSString *diagnosticsText;
@property (nonatomic, copy) NSString *tailText;
@property (nonatomic, copy) NSString *bundleText;
@property (nonatomic, assign) BOOL fetching;
@property (nonatomic, assign) NSUInteger tick;
@end

@implementation TMDebugViewController

- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _client = [TMClient sharedClient];
        _diagnosticsText = @"(loading diagnostics…)";
        _tailText = @"(loading tendiesd.log…)";
        _bundleText = @"Tap Refresh to collect a full local log bundle.";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Debug";
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    self.segments = [[UISegmentedControl alloc] initWithItems:@[ @"Live", @"Full Bundle" ]];
    self.segments.translatesAutoresizingMaskIntoConstraints = NO;
    self.segments.selectedSegmentIndex = 0;
    [self.segments addTarget:self action:@selector(segmentChanged) forControlEvents:UIControlEventValueChanged];

    self.textView = [[UITextView alloc] init];
    self.textView.translatesAutoresizingMaskIntoConstraints = NO;
    self.textView.editable = NO;
    self.textView.selectable = YES;
    self.textView.alwaysBounceVertical = YES;
    self.textView.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    self.textView.textColor = UIColor.labelColor;
    self.textView.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.textView.layer.cornerRadius = 10;
    self.textView.layer.masksToBounds = YES;
    self.textView.textContainerInset = UIEdgeInsetsMake(10, 8, 10, 8);
    self.textView.text = @"Loading…";

    [self.view addSubview:self.segments];
    [self.view addSubview:self.textView];

    UILayoutGuide *guide = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.segments.topAnchor constraintEqualToAnchor:guide.topAnchor constant:8],
        [self.segments.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:16],
        [self.segments.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-16],
        [self.textView.topAnchor constraintEqualToAnchor:self.segments.bottomAnchor constant:8],
        [self.textView.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:12],
        [self.textView.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-12],
        [self.textView.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor constant:-8]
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

- (void)fetchTail {
    if (self.fetching) return;
    self.fetching = YES;
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"logtail", @"lines": @250 } completion:^(NSDictionary *resp, NSError *err) {
        TMDebugViewController *self_ = weakSelf;
        if (!self_) return;
        self_.fetching = NO;
        if (err) {
            self_.tailText = [@"tendiesd.log error: " stringByAppendingString:err.localizedDescription];
        } else if (![resp[@"ok"] boolValue]) {
            NSString *message = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.";
            self_.tailText = [@"tendiesd.log error: " stringByAppendingString:message];
        } else {
            NSString *text = [resp[@"text"] isKindOfClass:NSString.class] ? resp[@"text"] : @"";
            NSString *mtime = [resp[@"mtime"] isKindOfClass:NSString.class] ? resp[@"mtime"] : @"?";
            NSNumber *size = [resp[@"size"] isKindOfClass:NSNumber.class] ? resp[@"size"] : @0;
            NSString *header = [NSString stringWithFormat:@"path: %@  size: %@ B  mtime: %@\n",
                                resp[@"path"] ?: @"?", size, mtime];
            self_.tailText = [header stringByAppendingString:text.length ? text : @"(empty)"];
        }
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

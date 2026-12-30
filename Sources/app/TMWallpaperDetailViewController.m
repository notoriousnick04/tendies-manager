#import "TMWallpaperDetailViewController.h"
#import "TMCommunityViewController.h"
#import "TMClient.h"
#import <WebKit/WebKit.h>
#import <ImageIO/ImageIO.h>

@interface TMWallpaperDetailViewController () <WKNavigationDelegate>
@property (nonatomic, strong) TMCommunityWallpaper *wallpaper;
@property (nonatomic, strong) TMCommunityCatalog *catalog;
@property (nonatomic, strong) TMClient *client;

@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIView *previewContainer;
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) UIActivityIndicatorView *previewSpinner;
@property (nonatomic, strong) UILabel *previewStatusLabel;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *creatorLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UILabel *descriptionLabel;
@property (nonatomic, strong) UIButton *installButton;
@property (nonatomic, strong) UIActivityIndicatorView *installSpinner;
@property (nonatomic, strong, nullable) NSURLSessionDataTask *previewDataTask;
@property (nonatomic, copy, nullable) NSString *previewDirectory;
@property (nonatomic, assign) BOOL installing;
@property (nonatomic, assign) BOOL installed;
@property (nonatomic, assign) BOOL previewSettled;
@end

@implementation TMWallpaperDetailViewController

- (instancetype)initWithWallpaper:(TMCommunityWallpaper *)wallpaper {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _wallpaper = wallpaper;
        _catalog = [TMCommunityCatalog sharedCatalog];
        _client = [TMClient sharedClient];
    }
    return self;
}

- (void)dealloc {
    [_previewDataTask cancel];
    _webView.navigationDelegate = nil;
    if (_previewDirectory.length > 0) {
        [[NSFileManager defaultManager] removeItemAtPath:_previewDirectory error:nil];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Preview";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;

    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.alwaysBounceVertical = YES;
    [self.view addSubview:self.scrollView];

    self.previewContainer = [[UIView alloc] init];
    self.previewContainer.translatesAutoresizingMaskIntoConstraints = NO;
    self.previewContainer.backgroundColor = UIColor.blackColor;
    self.previewContainer.layer.cornerRadius = 24;
    self.previewContainer.clipsToBounds = YES;
    self.previewContainer.layer.borderWidth = 0.5;
    self.previewContainer.layer.borderColor = UIColor.separatorColor.CGColor;

    WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
    config.allowsInlineMediaPlayback = YES;
    self.webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:config];
    self.webView.translatesAutoresizingMaskIntoConstraints = NO;
    self.webView.navigationDelegate = self;
    self.webView.opaque = NO;
    self.webView.backgroundColor = UIColor.clearColor;
    self.webView.scrollView.backgroundColor = UIColor.clearColor;
    self.webView.scrollView.scrollEnabled = NO;
    self.webView.scrollView.bounces = NO;
    self.webView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.webView.userInteractionEnabled = NO;
    self.webView.alpha = 0;
    [self.previewContainer addSubview:self.webView];

    self.previewSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.previewSpinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.previewSpinner.color = UIColor.whiteColor;
    self.previewSpinner.hidesWhenStopped = YES;
    [self.previewContainer addSubview:self.previewSpinner];

    self.previewStatusLabel = [[UILabel alloc] init];
    self.previewStatusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.previewStatusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.previewStatusLabel.textColor = UIColor.lightGrayColor;
    self.previewStatusLabel.textAlignment = NSTextAlignmentCenter;
    self.previewStatusLabel.numberOfLines = 0;
    self.previewStatusLabel.hidden = YES;
    [self.previewContainer addSubview:self.previewStatusLabel];

    self.nameLabel = [[UILabel alloc] init];
    self.nameLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    self.nameLabel.textColor = UIColor.labelColor;
    self.nameLabel.numberOfLines = 0;
    self.nameLabel.text = self.wallpaper.name;

    self.creatorLabel = [[UILabel alloc] init];
    self.creatorLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    self.creatorLabel.textColor = UIColor.secondaryLabelColor;
    self.creatorLabel.numberOfLines = 0;
    self.creatorLabel.text = [NSString stringWithFormat:@"by %@", self.wallpaper.creator];

    self.metaLabel = [[UILabel alloc] init];
    self.metaLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    self.metaLabel.textColor = UIColor.tertiaryLabelColor;
    self.metaLabel.numberOfLines = 0;
    self.metaLabel.text = @"Animated preview · CAPlayground Community";

    self.descriptionLabel = [[UILabel alloc] init];
    self.descriptionLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.descriptionLabel.textColor = UIColor.labelColor;
    self.descriptionLabel.numberOfLines = 0;
    self.descriptionLabel.text = self.wallpaper.summary.length > 0 ? self.wallpaper.summary : @"No description provided.";

    UIStackView *textStack = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.nameLabel, self.creatorLabel, self.metaLabel, self.descriptionLabel
    ]];
    textStack.translatesAutoresizingMaskIntoConstraints = NO;
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.alignment = UIStackViewAlignmentFill;
    textStack.spacing = 4;
    [textStack setCustomSpacing:14 afterView:self.metaLabel];

    [self.scrollView addSubview:self.previewContainer];
    [self.scrollView addSubview:textStack];

    self.installButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.installButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.installButton setTitle:@"Install Wallpaper" forState:UIControlStateNormal];
    [self.installButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [self.installButton setTitleColor:UIColor.whiteColor forState:UIControlStateDisabled];
    self.installButton.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    self.installButton.backgroundColor = UIColor.systemBlueColor;
    self.installButton.layer.cornerRadius = 15;
    [self.installButton addTarget:self action:@selector(didTapInstall) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.installButton];

    self.installSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.installSpinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.installSpinner.color = UIColor.whiteColor;
    self.installSpinner.hidesWhenStopped = YES;
    [self.installButton addSubview:self.installSpinner];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint *previewWidth = [self.previewContainer.widthAnchor constraintEqualToConstant:300];
    previewWidth.priority = UILayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.installButton.topAnchor constant:-12],

        [self.previewContainer.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:16],
        [self.previewContainer.centerXAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.centerXAnchor],
        [self.previewContainer.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:32],
        [self.previewContainer.trailingAnchor constraintLessThanOrEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-32],
        previewWidth,
        [self.previewContainer.heightAnchor constraintEqualToAnchor:self.previewContainer.widthAnchor multiplier:19.5 / 9.0],

        [self.webView.topAnchor constraintEqualToAnchor:self.previewContainer.topAnchor],
        [self.webView.leadingAnchor constraintEqualToAnchor:self.previewContainer.leadingAnchor],
        [self.webView.trailingAnchor constraintEqualToAnchor:self.previewContainer.trailingAnchor],
        [self.webView.bottomAnchor constraintEqualToAnchor:self.previewContainer.bottomAnchor],

        [self.previewSpinner.centerXAnchor constraintEqualToAnchor:self.previewContainer.centerXAnchor],
        [self.previewSpinner.centerYAnchor constraintEqualToAnchor:self.previewContainer.centerYAnchor],

        [self.previewStatusLabel.centerYAnchor constraintEqualToAnchor:self.previewContainer.centerYAnchor],
        [self.previewStatusLabel.leadingAnchor constraintEqualToAnchor:self.previewContainer.leadingAnchor constant:24],
        [self.previewStatusLabel.trailingAnchor constraintEqualToAnchor:self.previewContainer.trailingAnchor constant:-24],

        [textStack.topAnchor constraintEqualToAnchor:self.previewContainer.bottomAnchor constant:16],
        [textStack.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:24],
        [textStack.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-24],
        [textStack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-20],

        [self.installButton.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.installButton.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.installButton.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
        [self.installButton.heightAnchor constraintEqualToConstant:52],

        [self.installSpinner.trailingAnchor constraintEqualToAnchor:self.installButton.trailingAnchor constant:-18],
        [self.installSpinner.centerYAnchor constraintEqualToAnchor:self.installButton.centerYAnchor]
    ]];

    [self loadPreview];
    [self refreshInstalledState];
}

#pragma mark - Preview

static size_t TMGIFImageCount(NSData *data) {
    if (data.length == 0) return 0;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return 0;
    size_t count = CGImageSourceGetCount(source);
    CFRelease(source);
    return count;
}

- (void)loadPreview {
    NSURL *url = self.wallpaper.previewURL;
    if (!url) {
        [self showPreviewUnavailable:@"No animated preview available."];
        return;
    }
    [self.previewSpinner startAnimating];
    self.previewStatusLabel.hidden = YES;

    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task =
        [NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error.code == NSURLErrorCancelled) return;
            BOOL ok = !error && data.length > 0 &&
                (![response isKindOfClass:NSHTTPURLResponse.class] ||
                 ((NSHTTPURLResponse *)response).statusCode == 200);
            if (!ok) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf showPreviewUnavailable:@"Couldn't load the animated preview."];
                });
                return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool {
                    BOOL animated = TMGIFImageCount(data) > 1;
                    NSString *dirPath = nil;
                    NSURL *htmlURL = nil;
                    if (animated) {
                        dirPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                   [NSString stringWithFormat:@"tendies-preview-%@", NSUUID.UUID.UUIDString]];
                        NSFileManager *fm = NSFileManager.defaultManager;
                        NSError *dirError = nil;
                        if ([fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:&dirError]) {
                            NSString *gifPath = [dirPath stringByAppendingPathComponent:@"preview.gif"];
                            NSString *htmlPath = [dirPath stringByAppendingPathComponent:@"index.html"];
                            NSString *html =
                                @"<!doctype html><html><head><meta charset='utf-8'>"
                                 "<meta name='viewport' content='width=device-width,initial-scale=1'>"
                                 "<style>html,body{margin:0;padding:0;width:100%;height:100%;background:transparent;overflow:hidden}"
                                 "body{display:flex;align-items:center;justify-content:center}"
                                 "img{max-width:100%;max-height:100%;width:auto;height:auto;display:block}</style>"
                                 "</head><body><img src='preview.gif'></body></html>";
                            if ([data writeToFile:gifPath options:NSDataWritingAtomic error:nil] &&
                                [html writeToFile:htmlPath atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
                                htmlURL = [NSURL fileURLWithPath:htmlPath];
                            }
                        }
                        if (!htmlURL) {
                            [fm removeItemAtPath:dirPath error:nil];
                            dirPath = nil;
                        }
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        TMWallpaperDetailViewController *strongSelf = weakSelf;
                        if (!strongSelf) {
                            if (dirPath.length > 0) [[NSFileManager defaultManager] removeItemAtPath:dirPath error:nil];
                            return;
                        }
                        if (!htmlURL) {
                            [strongSelf showPreviewUnavailable:@"No animated preview available."];
                            return;
                        }
                        strongSelf.previewDirectory = dirPath;
                        NSURL *base = [NSURL fileURLWithPath:dirPath isDirectory:YES];
                        [strongSelf.webView loadFileURL:htmlURL allowingReadAccessToURL:base];
                    });
                }
            });
        }];
    self.previewDataTask = task;
    [task resume];
}

- (void)showPreviewUnavailable:(NSString *)message {
    [self.previewSpinner stopAnimating];
    self.webView.alpha = 0;
    self.previewStatusLabel.text = message;
    self.previewStatusLabel.hidden = NO;
}

- (void)revealPreviewIfReady {
    __weak typeof(self) weakSelf = self;
    [self.webView evaluateJavaScript:@"(function(){var i=document.images[0];return !!(i&&i.complete&&i.naturalWidth>0);})()"
                  completionHandler:^(id result, NSError *error) {
        TMWallpaperDetailViewController *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.previewSettled) return;
        strongSelf.previewSettled = YES;
        if ([result boolValue]) {
            [strongSelf.previewSpinner stopAnimating];
            strongSelf.previewStatusLabel.hidden = YES;
            strongSelf.webView.alpha = 1;
        } else {
            [strongSelf showPreviewUnavailable:@"No animated preview available."];
        }
    }];
}

#pragma mark - WKNavigationDelegate

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    [self revealPreviewIfReady];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (self.previewSettled) return;
    self.previewSettled = YES;
    [self showPreviewUnavailable:@"Couldn't play the animated preview."];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (self.previewSettled) return;
    self.previewSettled = YES;
    [self showPreviewUnavailable:@"Couldn't play the animated preview."];
}

#pragma mark - Daemon state

- (void)refreshInstalledState {
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"list" } completion:^(NSDictionary *resp, NSError *error) {
        TMWallpaperDetailViewController *strongSelf = weakSelf;
        if (!strongSelf || error || ![resp[@"ok"] boolValue]) return;
        NSArray *items = [resp[@"items"] isKindOfClass:NSArray.class] ? resp[@"items"] : nil;
        if (![items isKindOfClass:NSArray.class]) return;
        for (NSDictionary *item in items) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSString *name = [item[@"name"] isKindOfClass:NSString.class] ? item[@"name"] : nil;
            if (name && [name isEqualToString:strongSelf.wallpaper.name]) {
                [strongSelf markInstalled];
                break;
            }
        }
    }];
}

- (void)setInstalling:(BOOL)installing {
    _installing = installing;
    self.installButton.enabled = !installing && !self.installed;
    if (installing) {
        self.installButton.backgroundColor = UIColor.systemGrayColor;
        [self.installSpinner startAnimating];
    } else {
        [self.installSpinner stopAnimating];
        self.installButton.backgroundColor = self.installed ? UIColor.systemGrayColor : UIColor.systemBlueColor;
    }
}

- (void)markInstalled {
    if (self.installed) return;
    self.installed = YES;
    _installing = NO;
    [self.installButton setTitle:@"Installed" forState:UIControlStateNormal];
    self.installButton.enabled = NO;
    self.installButton.backgroundColor = UIColor.systemGrayColor;
    [self.installSpinner stopAnimating];
}

- (void)didTapInstall {
    if (self.installing || self.installed) return;
    self.installing = YES;
    [self.installButton setTitle:@"Downloading…" forState:UIControlStateNormal];

    TMCommunityWallpaper *item = self.wallpaper;
    NSString *safeID = item.wallpaperID.length ? item.wallpaperID : NSUUID.UUID.UUIDString;
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"] invertedSet];
    safeID = [[safeID componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@""];
    if (safeID.length == 0) safeID = NSUUID.UUID.UUIDString;

    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"cap-%@.tendies", safeID]];

    __weak typeof(self) weakSelf = self;
    [self.catalog downloadWallpaper:item to:[NSURL fileURLWithPath:tmpPath] completion:^(NSError *error) {
        TMWallpaperDetailViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        if (error) {
            strongSelf.installing = NO;
            [strongSelf.installButton setTitle:@"Install Wallpaper" forState:UIControlStateNormal];
            [strongSelf showAlertWithTitle:@"Download Failed" message:error.localizedDescription];
            return;
        }
        [strongSelf.installButton setTitle:@"Installing…" forState:UIControlStateNormal];
        [strongSelf.client sendRequestAsync:@{ @"op": @"install", @"path": tmpPath, @"name": item.name }
                                 completion:^(NSDictionary *resp, NSError *clientError) {
            TMWallpaperDetailViewController *s = weakSelf;
            if (!s) return;
            [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
            if (clientError) {
                s.installing = NO;
                [s.installButton setTitle:@"Install Wallpaper" forState:UIControlStateNormal];
                [s showAlertWithTitle:@"Install Failed" message:clientError.localizedDescription];
                return;
            }
            if (![resp[@"ok"] boolValue]) {
                s.installing = NO;
                [s.installButton setTitle:@"Install Wallpaper" forState:UIControlStateNormal];
                NSString *message = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.";
                [s showAlertWithTitle:@"Install Failed" message:message];
                return;
            }
            NSDictionary *record = [resp[@"record"] isKindOfClass:NSDictionary.class] ? resp[@"record"] : @{};
            NSNumber *count = [record[@"descriptorCount"] isKindOfClass:NSNumber.class] ? record[@"descriptorCount"] : @1;
            NSMutableString *message = [NSMutableString stringWithFormat:
                @"“%@” is installed — %@ descriptor%@ added to PosterBoard. It will show up in the wallpaper picker shortly.",
                item.name, count, count.integerValue == 1 ? @"" : @"s"];
            NSArray *warnings = [resp[@"warnings"] isKindOfClass:NSArray.class] ? resp[@"warnings"] : nil;
            if (warnings.count > 0) {
                [message appendFormat:@"\n\nNotes:\n%@", [warnings componentsJoinedByString:@"\n"]];
            }
            [s markInstalled];
            [[NSNotificationCenter defaultCenter] postNotificationName:TMInstalledWallpapersDidChangeNotification object:nil];
            [s showAlertWithTitle:@"Installed" message:message];
        }];
    }];
}

- (void)showAlertWithTitle:(NSString *)title message:(nullable NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

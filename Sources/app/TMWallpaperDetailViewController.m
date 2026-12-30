#import "TMWallpaperDetailViewController.h"
#import "TMCommunityViewController.h"
#import "TMImageCache.h"
#import "TMClient.h"
#import <WebKit/WebKit.h>

@interface TMWallpaperDetailViewController () <WKNavigationDelegate>
@property (nonatomic, strong) TMCommunityWallpaper *wallpaper;
@property (nonatomic, strong) TMCommunityCatalog *catalog;
@property (nonatomic, strong) TMClient *client;

@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIView *previewContainer;
@property (nonatomic, strong) UIImageView *posterView;
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) UIActivityIndicatorView *previewSpinner;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *creatorLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UILabel *descriptionLabel;
@property (nonatomic, strong) UIButton *installButton;
@property (nonatomic, strong) UIActivityIndicatorView *installSpinner;
@property (nonatomic, strong, nullable) id<TMImageLoadTask> posterTask;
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
    [_posterTask cancel];
    _webView.navigationDelegate = nil;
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

    self.posterView = [[UIImageView alloc] init];
    self.posterView.translatesAutoresizingMaskIntoConstraints = NO;
    self.posterView.contentMode = UIViewContentModeScaleAspectFit;
    [self.previewContainer addSubview:self.posterView];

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
    self.webView.alpha = 0; // stays in the render tree so the GIF animates while the poster is up
    [self.previewContainer addSubview:self.webView];

    self.previewSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.previewSpinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.previewSpinner.color = UIColor.whiteColor;
    self.previewSpinner.hidesWhenStopped = YES;
    [self.previewContainer addSubview:self.previewSpinner];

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

        [self.posterView.topAnchor constraintEqualToAnchor:self.previewContainer.topAnchor],
        [self.posterView.leadingAnchor constraintEqualToAnchor:self.previewContainer.leadingAnchor],
        [self.posterView.trailingAnchor constraintEqualToAnchor:self.previewContainer.trailingAnchor],
        [self.posterView.bottomAnchor constraintEqualToAnchor:self.previewContainer.bottomAnchor],

        [self.webView.topAnchor constraintEqualToAnchor:self.previewContainer.topAnchor],
        [self.webView.leadingAnchor constraintEqualToAnchor:self.previewContainer.leadingAnchor],
        [self.webView.trailingAnchor constraintEqualToAnchor:self.previewContainer.trailingAnchor],
        [self.webView.bottomAnchor constraintEqualToAnchor:self.previewContainer.bottomAnchor],

        [self.previewSpinner.centerXAnchor constraintEqualToAnchor:self.previewContainer.centerXAnchor],
        [self.previewSpinner.centerYAnchor constraintEqualToAnchor:self.previewContainer.centerYAnchor],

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

- (void)loadPreview {
    if (!self.wallpaper.previewURL) {
        [self.previewSpinner stopAnimating];
        return;
    }
    [self.previewSpinner startAnimating];

    __weak typeof(self) weakSelf = self;
    self.posterTask = [[TMImageCache sharedCache] loadPosterAtURL:self.wallpaper.previewURL
                                                       completion:^(UIImage *image) {
        TMWallpaperDetailViewController *strongSelf = weakSelf;
        if (!strongSelf || !image) return;
        strongSelf.posterView.image = image;
    }];

    NSString *src = self.wallpaper.previewURL.absoluteString;
    src = [src stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    NSString *html = [NSString stringWithFormat:
        @"<!doctype html><html><head><meta name='viewport' content='width=device-width,initial-scale=1'>"
         "<style>html,body{margin:0;padding:0;width:100%%;height:100%%;background:transparent;overflow:hidden}"
         "body{display:flex;align-items:center;justify-content:center}"
         "img{max-width:100%%;max-height:100%%;width:auto;height:auto;display:block;-webkit-user-select:none}</style>"
         "</head><body><img src='%@'></body></html>", src];
    [self.webView loadHTMLString:html baseURL:nil];
}

#pragma mark - WKNavigationDelegate

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    if (self.previewSettled) return;
    self.previewSettled = YES;
    self.webView.alpha = 1;
    [self.previewSpinner stopAnimating];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (self.previewSettled) return;
    self.previewSettled = YES;
    [self.previewSpinner stopAnimating];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (self.previewSettled) return;
    self.previewSettled = YES;
    [self.previewSpinner stopAnimating];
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

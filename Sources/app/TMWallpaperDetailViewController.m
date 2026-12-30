#import "TMWallpaperDetailViewController.h"
#import "TMCommunityViewController.h"
#import "TMImageCache.h"
#import "TMClient.h"

@interface TMWallpaperDetailViewController ()
@property (nonatomic, strong) TMCommunityWallpaper *wallpaper;
@property (nonatomic, strong) TMCommunityCatalog *catalog;
@property (nonatomic, strong) TMClient *client;

@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIImageView *previewView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *creatorLabel;
@property (nonatomic, strong) UILabel *descriptionLabel;
@property (nonatomic, strong) UIButton *installButton;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong, nullable) id<TMImageLoadTask> previewTask;
@property (nonatomic, assign) BOOL installing;
@property (nonatomic, assign) BOOL installed;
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
    [_previewTask cancel];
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

    self.previewView = [[UIImageView alloc] init];
    self.previewView.translatesAutoresizingMaskIntoConstraints = NO;
    self.previewView.contentMode = UIViewContentModeScaleAspectFit;
    self.previewView.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.previewView.layer.cornerRadius = 22;
    self.previewView.clipsToBounds = YES;
    self.previewView.layer.borderWidth = 0.5;
    self.previewView.layer.borderColor = UIColor.separatorColor.CGColor;

    self.nameLabel = [[UILabel alloc] init];
    self.nameLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    self.nameLabel.textColor = UIColor.labelColor;
    self.nameLabel.numberOfLines = 0;
    self.nameLabel.text = self.wallpaper.name;

    self.creatorLabel = [[UILabel alloc] init];
    self.creatorLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    self.creatorLabel.textColor = UIColor.secondaryLabelColor;
    self.creatorLabel.numberOfLines = 0;
    self.creatorLabel.text = [NSString stringWithFormat:@"by %@ · CAPlayground Community", self.wallpaper.creator];

    self.descriptionLabel = [[UILabel alloc] init];
    self.descriptionLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.descriptionLabel.textColor = UIColor.labelColor;
    self.descriptionLabel.numberOfLines = 0;
    self.descriptionLabel.text = self.wallpaper.summary.length > 0 ? self.wallpaper.summary : @"No description provided.";

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.previewView, self.nameLabel, self.creatorLabel, self.descriptionLabel
    ]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentFill;
    stack.spacing = 8;
    [stack setCustomSpacing:16 afterView:self.previewView];
    [stack setCustomSpacing:2 afterView:self.nameLabel];
    [self.scrollView addSubview:stack];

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

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.spinner.color = UIColor.whiteColor;
    self.spinner.hidesWhenStopped = YES;
    [self.installButton addSubview:self.spinner];

    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.installButton.topAnchor constant:-12],

        [stack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:12],
        [stack.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:24],
        [stack.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-24],
        [stack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-16],

        [self.previewView.heightAnchor constraintEqualToAnchor:self.previewView.widthAnchor multiplier:16.0 / 9.0],

        [self.installButton.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [self.installButton.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [self.installButton.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-16],
        [self.installButton.heightAnchor constraintEqualToConstant:52],

        [self.spinner.trailingAnchor constraintEqualToAnchor:self.installButton.trailingAnchor constant:-18],
        [self.spinner.centerYAnchor constraintEqualToAnchor:self.installButton.centerYAnchor]
    ]];

    [self loadPreview];
}

- (void)loadPreview {
    if (!self.wallpaper.previewURL) return;
    __weak typeof(self) weakSelf = self;
    self.previewTask = [[TMImageCache sharedCache] loadAnimatedPreviewAtURL:self.wallpaper.previewURL
                                                          progress:^(TMAnimatedImage *partial) {
        TMWallpaperDetailViewController *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.previewView.animationImages.count > 0) return;
        if (partial.poster) strongSelf.previewView.image = partial.poster;
    }
                                                         completion:^(TMAnimatedImage *image) {
        TMWallpaperDetailViewController *strongSelf = weakSelf;
        if (!strongSelf || !image) return;
        if (image.frames.count > 0) {
            strongSelf.previewView.image = nil;
            strongSelf.previewView.animationImages = image.frames;
            strongSelf.previewView.animationDuration = image.duration;
            strongSelf.previewView.animationRepeatCount = 0;
            [strongSelf.previewView startAnimating];
        } else {
            strongSelf.previewView.image = image.poster;
        }
    }];
}

- (void)setInstalling:(BOOL)installing {
    _installing = installing;
    self.installButton.enabled = !installing && !self.installed;
    if (installing) {
        self.installButton.backgroundColor = UIColor.systemGrayColor;
        [self.spinner startAnimating];
    } else {
        [self.spinner stopAnimating];
        self.installButton.backgroundColor = self.installed ? UIColor.systemGrayColor : UIColor.systemBlueColor;
    }
}

- (void)markInstalled {
    self.installed = YES;
    [self.installButton setTitle:@"Installed" forState:UIControlStateNormal];
    self.installButton.enabled = NO;
    self.installButton.backgroundColor = UIColor.systemGrayColor;
    [self.spinner stopAnimating];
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
        TMWallpaperDetailViewController *self_ = weakSelf;
        if (!self_) return;
        if (error) {
            self_.installing = NO;
            [self_.installButton setTitle:@"Install Wallpaper" forState:UIControlStateNormal];
            [self_ showAlertWithTitle:@"Download Failed" message:error.localizedDescription];
            return;
        }
        [self_.installButton setTitle:@"Installing…" forState:UIControlStateNormal];
        [self_.client sendRequestAsync:@{ @"op": @"install", @"path": tmpPath, @"name": item.name }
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

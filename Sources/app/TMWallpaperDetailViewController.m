#import "TMWallpaperDetailViewController.h"
#import "TMCommunityViewController.h"
#import "TMClient.h"
#import "TMCollectionsRefresh.h"
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>

static double TMGIFDelayAtIndex(CGImageSourceRef source, size_t index) {
    CFDictionaryRef propsRef = CGImageSourceCopyPropertiesAtIndex(source, index, NULL);
    if (!propsRef) return 0.1;
    NSDictionary *props = CFBridgingRelease(propsRef);
    NSDictionary *gif = props[(NSString *)kCGImagePropertyGIFDictionary];
    NSNumber *delay = gif[(NSString *)kCGImagePropertyGIFUnclampedDelayTime];
    if (![delay isKindOfClass:NSNumber.class] || delay.doubleValue <= 0.001) {
        delay = gif[(NSString *)kCGImagePropertyGIFDelayTime];
    }
    double value = [delay isKindOfClass:NSNumber.class] ? delay.doubleValue : 0.1;
    if (value < 0.02) value = 0.02;
    if (value > 1.0) value = 1.0;
    return value;
}

@class TMGIFAnimator;

@interface TMGIFDisplayProxy : NSObject
@property (nonatomic, weak, nullable) TMGIFAnimator *target;
- (void)tick:(CADisplayLink *)link;
@end

/// Plays every frame of a GIF at its native timing using a display link.
/// Frames are decoded lazily on a serial queue and kept in a small NSCache
/// window, so long wallpapers (300+ frames) never sit decoded in memory at once.
@interface TMGIFAnimator : NSObject
@property (nonatomic, copy, nullable) void (^frameHandler)(UIImage *image);
@property (nonatomic, readonly) NSUInteger frameCount;
- (nullable instancetype)initWithData:(NSData *)data maxPixel:(CGFloat)maxPixel;
- (void)start;
- (void)stop;
- (void)tick:(CADisplayLink *)link;
@end

@interface TMGIFAnimator ()
@property (nonatomic, assign) CGImageSourceRef source;
@property (nonatomic, copy) NSArray<NSNumber *> *cumulative;
@property (nonatomic, assign) NSTimeInterval totalDuration;
@property (nonatomic, assign) CGFloat maxPixel;
@property (nonatomic, strong) NSCache<NSNumber *, UIImage *> *frames;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *queued;
@property (nonatomic, strong) dispatch_queue_t decodeQueue;
@property (nonatomic, strong, nullable) CADisplayLink *link;
@property (nonatomic, strong, nullable) TMGIFDisplayProxy *proxy;
@property (nonatomic, assign) CFTimeInterval startTime;
@property (nonatomic, assign) NSInteger lastShownIndex;
@property (atomic, assign) BOOL running;
@property (atomic, assign) BOOL cancelled;
@property (nonatomic, assign) BOOL hasShownFrame;
@end

@implementation TMGIFDisplayProxy
- (void)tick:(CADisplayLink *)link {
    [self.target tick:link];
}
@end

@implementation TMGIFAnimator

- (nullable instancetype)initWithData:(NSData *)data maxPixel:(CGFloat)maxPixel {
    if (data.length == 0) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return nil;
    size_t count = CGImageSourceGetCount(source);
    if (count <= 1) {
        CFRelease(source);
        return nil;
    }
    NSMutableArray<NSNumber *> *cumulative = [NSMutableArray arrayWithCapacity:count];
    double total = 0;
    for (size_t i = 0; i < count; i++) {
        total += TMGIFDelayAtIndex(source, i);
        [cumulative addObject:@(total)];
    }
    self = [super init];
    if (!self) {
        CFRelease(source);
        return nil;
    }
    _source = source;
    _cumulative = cumulative;
    _totalDuration = total > 0.02 ? total : 0.1 * (double)count;
    _maxPixel = maxPixel;
    _frames = [[NSCache alloc] init];
    _frames.totalCostLimit = 24 * 1024 * 1024;
    _frames.countLimit = 28;
    _queued = [NSMutableSet set];
    _decodeQueue = dispatch_queue_create("com.killywilly.tendies.gifdecode", DISPATCH_QUEUE_SERIAL);
    _lastShownIndex = -1;
    return self;
}

- (void)dealloc {
    [_link invalidate];
    if (_source) CFRelease(_source);
}

- (NSUInteger)frameCount {
    return self.cumulative.count;
}

- (nullable UIImage *)decodeFrameAtIndex:(NSUInteger)index {
    if (index >= self.cumulative.count || self.cancelled) return nil;
    NSDictionary *opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(self.maxPixel),
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES
    };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(self.source, index, (__bridge CFDictionaryRef)opts);
    if (!cg) cg = CGImageSourceCreateImageAtIndex(self.source, index, NULL);
    if (!cg) return nil;
    UIImage *image = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return image;
}

- (void)prefetchFrom:(NSUInteger)start count:(NSUInteger)count {
    NSUInteger total = self.cumulative.count;
    if (total == 0 || self.cancelled) return;
    NSMutableArray<NSNumber *> *indices = [NSMutableArray arrayWithCapacity:count];
    @synchronized (self.queued) {
        for (NSUInteger k = 0; k < count; k++) {
            NSNumber *key = @((start + k) % total);
            if ([self.frames objectForKey:key] || [self.queued containsObject:key]) continue;
            [self.queued addObject:key];
            [indices addObject:key];
        }
    }
    if (indices.count == 0) return;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.decodeQueue, ^{
        TMGIFAnimator *strongSelf = weakSelf;
        if (!strongSelf) return;
        for (NSNumber *key in indices) {
            if (strongSelf.cancelled) break;
            @autoreleasepool {
                UIImage *image = [strongSelf decodeFrameAtIndex:key.unsignedIntegerValue];
                if (image) {
                    NSUInteger cost = (NSUInteger)(image.size.width * image.scale * image.size.height * image.scale * 4.0);
                    [strongSelf.frames setObject:image forKey:key cost:cost];
                }
            }
            @synchronized (strongSelf.queued) {
                [strongSelf.queued removeObject:key];
            }
        }
    });
}

- (void)start {
    if (self.running) return;
    self.cancelled = NO;
    self.running = YES;
    self.startTime = CACurrentMediaTime();
    self.lastShownIndex = -1;
    self.hasShownFrame = NO;
    self.proxy = [[TMGIFDisplayProxy alloc] init];
    self.proxy.target = self;
    self.link = [CADisplayLink displayLinkWithTarget:self.proxy selector:@selector(tick:)];
    self.link.preferredFramesPerSecond = 60;
    [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [self prefetchFrom:0 count:8];
}

- (void)stop {
    self.running = NO;
    self.cancelled = YES;
    [self.link invalidate];
    self.link = nil;
    self.proxy = nil;
}

- (void)tick:(CADisplayLink *)link {
    if (!self.running) return;
    NSUInteger total = self.cumulative.count;
    if (total == 0) return;
    NSTimeInterval elapsed = CACurrentMediaTime() - self.startTime;
    double t = fmod(elapsed, self.totalDuration);
    NSUInteger idx = total - 1;
    for (NSUInteger i = 0; i < total; i++) {
        if (t < self.cumulative[i].doubleValue) {
            idx = i;
            break;
        }
    }
    UIImage *image = [self.frames objectForKey:@(idx)];
    if (image) {
        if (!self.hasShownFrame || (NSInteger)idx != self.lastShownIndex) {
            self.hasShownFrame = YES;
            self.lastShownIndex = (NSInteger)idx;
            if (self.frameHandler) self.frameHandler(image);
        }
        [self prefetchFrom:(idx + 1) % total count:8];
    } else {
        [self prefetchFrom:idx count:8];
    }
}

@end

@interface TMWallpaperDetailViewController () <UIScrollViewDelegate>
@property (nonatomic, strong) TMCommunityWallpaper *wallpaper;
@property (nonatomic, strong) TMCommunityCatalog *catalog;
@property (nonatomic, strong) TMClient *client;

@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIView *previewContainer;
@property (nonatomic, strong) UIImageView *frameView;
@property (nonatomic, strong) UIActivityIndicatorView *previewSpinner;
@property (nonatomic, strong) UILabel *previewStatusLabel;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *creatorLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UILabel *descriptionLabel;
@property (nonatomic, strong) UIButton *installButton;
@property (nonatomic, strong) UIActivityIndicatorView *installSpinner;
@property (nonatomic, strong, nullable) NSURLSessionDataTask *previewDataTask;
@property (nonatomic, strong, nullable) TMGIFAnimator *animator;
@property (nonatomic, assign) BOOL previewRevealed;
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
    [_previewDataTask cancel];
    [_animator stop];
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

    self.frameView = [[UIImageView alloc] init];
    self.frameView.translatesAutoresizingMaskIntoConstraints = NO;
    self.frameView.contentMode = UIViewContentModeScaleAspectFit;
    self.frameView.backgroundColor = UIColor.clearColor;
    [self.previewContainer addSubview:self.frameView];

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

        [self.frameView.topAnchor constraintEqualToAnchor:self.previewContainer.topAnchor],
        [self.frameView.leadingAnchor constraintEqualToAnchor:self.previewContainer.leadingAnchor],
        [self.frameView.trailingAnchor constraintEqualToAnchor:self.previewContainer.trailingAnchor],
        [self.frameView.bottomAnchor constraintEqualToAnchor:self.previewContainer.bottomAnchor],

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
                    TMGIFAnimator *animator = [[TMGIFAnimator alloc] initWithData:data maxPixel:360.0];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        TMWallpaperDetailViewController *strongSelf = weakSelf;
                        if (!strongSelf) {
                            [animator stop];
                            return;
                        }
                        if (!animator) {
                            [strongSelf showPreviewUnavailable:@"No animated preview available."];
                            return;
                        }
                        strongSelf.animator = animator;
                        __weak typeof(strongSelf) weakVC = strongSelf;
                        animator.frameHandler = ^(UIImage *image) {
                            TMWallpaperDetailViewController *vc = weakVC;
                            if (!vc) return;
                            vc.frameView.image = image;
                            if (!vc.previewRevealed) {
                                vc.previewRevealed = YES;
                                [vc.previewSpinner stopAnimating];
                                vc.previewStatusLabel.hidden = YES;
                            }
                        };
                        [animator start];
                    });
                }
            });
        }];
    self.previewDataTask = task;
    [task resume];
}

- (void)showPreviewUnavailable:(NSString *)message {
    [self.previewSpinner stopAnimating];
    self.frameView.image = nil;
    self.previewStatusLabel.text = message;
    self.previewStatusLabel.hidden = NO;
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
            TMTriggerCollectionsRefresh();
            NSMutableString *message = [NSMutableString stringWithFormat:
                @"“%@” is installed — %@ descriptor%@ added to PosterBoard.\n\nPosterBoard was restarted and Collections is reloading. It can take a few minutes to appear under Add New Wallpaper → Collections. If it does not show up, tap Refresh Collections in the … menu or reboot.",
                item.name, count, count.integerValue == 1 ? @"" : @"s"];
            NSArray *warnings = [resp[@"warnings"] isKindOfClass:NSArray.class] ? resp[@"warnings"] : nil;
            if (warnings.count > 0) {
                [message appendFormat:@"\n\nNotes:\n%@", [warnings componentsJoinedByString:@"\n"]];
            }
            [s markInstalled];
            [[NSNotificationCenter defaultCenter] postNotificationName:TMInstalledWallpapersDidChangeNotification object:nil];
            [s showAlertWithTitle:@"Installed" message:message offerRespring:YES];
        }];
    }];
}

- (void)performRespring {
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"respring" } completion:^(NSDictionary *resp, NSError *err) {
        TMWallpaperDetailViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        if (err || ![resp[@"ok"] boolValue]) {
            NSString *message = err ? err.localizedDescription
                : ([resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Could not respring.");
            [strongSelf showAlertWithTitle:@"Respring Failed" message:message];
        }
    }];
}

- (void)showAlertWithTitle:(NSString *)title message:(nullable NSString *)message {
    [self showAlertWithTitle:title message:message offerRespring:NO];
}

- (void)showAlertWithTitle:(NSString *)title
                   message:(nullable NSString *)message
             offerRespring:(BOOL)offer {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    if (offer) {
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"Not Now" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Respring" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [weakSelf performRespring];
        }]];
    } else {
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    }
    [self presentViewController:alert animated:YES completion:nil];
}

@end

#import "TMWallpaperDetailViewController.h"
#import "TMCommunityViewController.h"
#import "TMClient.h"
#import "TMCollectionsRefresh.h"
#import "TMTheme.h"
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
    _decodeQueue = dispatch_queue_create("com.notoriousnick04.tendies.gifdecode", DISPATCH_QUEUE_SERIAL);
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

#pragma mark - Detail controller

@interface TMWallpaperDetailViewController () <UIScrollViewDelegate>
@property (nonatomic, strong) TMCommunityWallpaper *wallpaper;
@property (nonatomic, strong) TMCommunityCatalog *catalog;
@property (nonatomic, strong) TMClient *client;

@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIView *previewShadow;
@property (nonatomic, strong) UIView *previewContainer;
@property (nonatomic, strong) UIImageView *frameView;
@property (nonatomic, strong) UIActivityIndicatorView *previewSpinner;
@property (nonatomic, strong) UILabel *previewStatusLabel;
@property (nonatomic, strong) UILabel *liveBadge;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *creatorLabel;
@property (nonatomic, strong) UILabel *descriptionLabel;
@property (nonatomic, strong) UILabel *dateLabel;
@property (nonatomic, strong) UIStackView *chipsRow;
@property (nonatomic, strong) UIVisualEffectView *installBar;
@property (nonatomic, strong) TMGradientButton *installButton;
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
    self.navigationController.navigationBar.prefersLargeTitles = NO;
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;

    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.alwaysBounceVertical = YES;
    self.scrollView.showsVerticalScrollIndicator = YES;
    UIEdgeInsets scrollInset = self.scrollView.contentInset;
    scrollInset.bottom = 8.0;
    self.scrollView.contentInset = scrollInset;
    [self.view addSubview:self.scrollView];

    // Hero preview with ambient shadow.
    self.previewShadow = [[UIView alloc] init];
    self.previewShadow.translatesAutoresizingMaskIntoConstraints = NO;
    self.previewShadow.backgroundColor = UIColor.blackColor;
    self.previewShadow.layer.cornerRadius = 26.0;
    self.previewShadow.layer.cornerCurve = kCACornerCurveContinuous;
    [TMTheme applyCardShadowToLayer:self.previewShadow.layer];
    self.previewShadow.layer.shadowOpacity = 0.22f;
    self.previewShadow.layer.shadowRadius = 18.0;
    self.previewShadow.layer.shadowOffset = CGSizeMake(0.0, 8.0);
    [self.scrollView addSubview:self.previewShadow];

    self.previewContainer = [[UIView alloc] init];
    self.previewContainer.translatesAutoresizingMaskIntoConstraints = NO;
    self.previewContainer.backgroundColor = UIColor.blackColor;
    self.previewContainer.layer.cornerRadius = 26.0;
    self.previewContainer.layer.cornerCurve = kCACornerCurveContinuous;
    self.previewContainer.clipsToBounds = YES;
    [self.previewShadow addSubview:self.previewContainer];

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

    self.liveBadge = [TMTheme pillLabelWithText:@"LIVE PREVIEW"
                                         symbol:@"play.circle.fill"
                                      textColor:UIColor.whiteColor
                                backgroundColor:[UIColor colorWithWhite:0.0 alpha:0.42]];
    self.liveBadge.translatesAutoresizingMaskIntoConstraints = NO;
    self.liveBadge.hidden = (self.wallpaper.previewURL == nil);
    [self.previewContainer addSubview:self.liveBadge];

    // Info card.
    UIView *infoCard = [[UIView alloc] init];
    infoCard.translatesAutoresizingMaskIntoConstraints = NO;
    infoCard.backgroundColor = [TMTheme cardColor];
    infoCard.layer.cornerRadius = 22.0;
    infoCard.layer.cornerCurve = kCACornerCurveContinuous;
    infoCard.layer.borderWidth = 0.5;
    infoCard.layer.borderColor = [TMTheme cardStrokeColor].CGColor;
    [self.scrollView addSubview:infoCard];

    self.nameLabel = [[UILabel alloc] init];
    self.nameLabel.font = [TMTheme roundedFontOfSize:25 weight:UIFontWeightBold];
    self.nameLabel.textColor = UIColor.labelColor;
    self.nameLabel.numberOfLines = 0;
    self.nameLabel.text = self.wallpaper.name;

    UIImageView *avatarView = [[UIImageView alloc] init];
    avatarView.translatesAutoresizingMaskIntoConstraints = NO;
    avatarView.image = [TMTheme iconTileWithSymbol:@"person.fill"
                                               size:28.0
                                             colors:[TMTheme accentGradientColors]
                                       cornerRadius:14.0];
    [avatarView.widthAnchor constraintEqualToConstant:28.0].active = YES;
    [avatarView.heightAnchor constraintEqualToConstant:28.0].active = YES;

    self.creatorLabel = [[UILabel alloc] init];
    self.creatorLabel.font = [TMTheme roundedFontOfSize:14 weight:UIFontWeightSemibold];
    self.creatorLabel.textColor = UIColor.secondaryLabelColor;
    self.creatorLabel.numberOfLines = 1;
    self.creatorLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.creatorLabel.text = self.wallpaper.creator;
    [self.creatorLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *byLabel = [[UILabel alloc] init];
    byLabel.text = @"by";
    byLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    byLabel.textColor = UIColor.tertiaryLabelColor;

    UIStackView *creatorRow = [[UIStackView alloc] initWithArrangedSubviews:@[ avatarView, byLabel, self.creatorLabel ]];
    creatorRow.axis = UILayoutConstraintAxisHorizontal;
    creatorRow.alignment = UIStackViewAlignmentCenter;
    creatorRow.spacing = 6.0;
    [creatorRow setCustomSpacing:8.0 afterView:avatarView];

    self.chipsRow = [[UIStackView alloc] init];
    self.chipsRow.axis = UILayoutConstraintAxisHorizontal;
    self.chipsRow.alignment = UIStackViewAlignmentCenter;
    self.chipsRow.spacing = 6.0;
    [self populateChips];

    UIView *divider = [[UIView alloc] init];
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    divider.backgroundColor = UIColor.separatorColor;
    [divider.heightAnchor constraintEqualToConstant:0.5].active = YES;

    UILabel *aboutLabel = [[UILabel alloc] init];
    aboutLabel.text = @"ABOUT";
    aboutLabel.font = [TMTheme roundedFontOfSize:11 weight:UIFontWeightBold];
    aboutLabel.textColor = UIColor.tertiaryLabelColor;

    self.descriptionLabel = [[UILabel alloc] init];
    self.descriptionLabel.numberOfLines = 0;
    self.descriptionLabel.textColor = UIColor.labelColor;
    NSString *summary = self.wallpaper.summary.length > 0 ? self.wallpaper.summary : @"No description provided.";
    NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
    para.lineSpacing = 3.0;
    self.descriptionLabel.attributedText = [[NSAttributedString alloc] initWithString:summary attributes:@{
        NSFontAttributeName: [UIFont preferredFontForTextStyle:UIFontTextStyleBody],
        NSForegroundColorAttributeName: UIColor.labelColor,
        NSParagraphStyleAttributeName: para
    }];

    NSMutableArray<UIView *> *infoViews = [NSMutableArray arrayWithObjects:
        self.nameLabel, creatorRow, self.chipsRow, divider, aboutLabel, self.descriptionLabel, nil];

    if (self.wallpaper.date > 0) {
        NSDate *date = [NSDate dateWithTimeIntervalSince1970:self.wallpaper.date];
        NSString *dateText = [NSDateFormatter localizedStringFromDate:date
                                                            dateStyle:NSDateFormatterLongStyle
                                                            timeStyle:NSDateFormatterNoStyle];
        UIImageView *calIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"calendar"]];
        calIcon.tintColor = UIColor.tertiaryLabelColor;
        calIcon.contentMode = UIViewContentModeScaleAspectFit;
        [calIcon.widthAnchor constraintEqualToConstant:13.0].active = YES;
        [calIcon.heightAnchor constraintEqualToConstant:13.0].active = YES;
        self.dateLabel = [[UILabel alloc] init];
        self.dateLabel.text = dateText;
        self.dateLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption2];
        self.dateLabel.textColor = UIColor.tertiaryLabelColor;
        UIStackView *dateRow = [[UIStackView alloc] initWithArrangedSubviews:@[ calIcon, self.dateLabel ]];
        dateRow.axis = UILayoutConstraintAxisHorizontal;
        dateRow.alignment = UIStackViewAlignmentCenter;
        dateRow.spacing = 5.0;
        [infoViews addObject:dateRow];
    }

    UIStackView *infoStack = [[UIStackView alloc] initWithArrangedSubviews:infoViews];
    infoStack.translatesAutoresizingMaskIntoConstraints = NO;
    infoStack.axis = UILayoutConstraintAxisVertical;
    infoStack.alignment = UIStackViewAlignmentFill;
    infoStack.spacing = 10.0;
    [infoStack setCustomSpacing:12.0 afterView:self.nameLabel];
    [infoStack setCustomSpacing:14.0 afterView:self.chipsRow];
    [infoStack setCustomSpacing:14.0 afterView:divider];
    [infoStack setCustomSpacing:6.0 afterView:aboutLabel];
    [infoCard addSubview:infoStack];

    // Sticky install bar.
    self.installBar = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial]];
    self.installBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.installBar];

    UIView *hairline = [[UIView alloc] init];
    hairline.translatesAutoresizingMaskIntoConstraints = NO;
    hairline.backgroundColor = UIColor.separatorColor;
    [self.installBar.contentView addSubview:hairline];

    self.installButton = [[TMGradientButton alloc] initWithTitle:@"Install Wallpaper" symbol:@"arrow.down.circle.fill"];
    self.installButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.installButton.cornerRadius = 16.0;
    [self.installButton addTarget:self action:@selector(didTapInstall) forControlEvents:UIControlEventTouchUpInside];
    [self.installBar.contentView addSubview:self.installButton];

    self.installSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.installSpinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.installSpinner.color = UIColor.whiteColor;
    self.installSpinner.hidesWhenStopped = YES;
    [self.installButton addSubview:self.installSpinner];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.installBar.topAnchor],

        [self.previewShadow.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:16.0],
        [self.previewShadow.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:20.0],
        [self.previewShadow.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-20.0],
        [self.previewShadow.heightAnchor constraintEqualToAnchor:self.previewShadow.widthAnchor multiplier:19.5 / 9.0],

        [self.previewContainer.topAnchor constraintEqualToAnchor:self.previewShadow.topAnchor],
        [self.previewContainer.leadingAnchor constraintEqualToAnchor:self.previewShadow.leadingAnchor],
        [self.previewContainer.trailingAnchor constraintEqualToAnchor:self.previewShadow.trailingAnchor],
        [self.previewContainer.bottomAnchor constraintEqualToAnchor:self.previewShadow.bottomAnchor],

        [self.frameView.topAnchor constraintEqualToAnchor:self.previewContainer.topAnchor],
        [self.frameView.leadingAnchor constraintEqualToAnchor:self.previewContainer.leadingAnchor],
        [self.frameView.trailingAnchor constraintEqualToAnchor:self.previewContainer.trailingAnchor],
        [self.frameView.bottomAnchor constraintEqualToAnchor:self.previewContainer.bottomAnchor],

        [self.previewSpinner.centerXAnchor constraintEqualToAnchor:self.previewContainer.centerXAnchor],
        [self.previewSpinner.centerYAnchor constraintEqualToAnchor:self.previewContainer.centerYAnchor],

        [self.previewStatusLabel.centerYAnchor constraintEqualToAnchor:self.previewContainer.centerYAnchor],
        [self.previewStatusLabel.leadingAnchor constraintEqualToAnchor:self.previewContainer.leadingAnchor constant:24.0],
        [self.previewStatusLabel.trailingAnchor constraintEqualToAnchor:self.previewContainer.trailingAnchor constant:-24.0],

        [self.liveBadge.topAnchor constraintEqualToAnchor:self.previewContainer.topAnchor constant:12.0],
        [self.liveBadge.leadingAnchor constraintEqualToAnchor:self.previewContainer.leadingAnchor constant:12.0],

        [infoCard.topAnchor constraintEqualToAnchor:self.previewShadow.bottomAnchor constant:18.0],
        [infoCard.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:20.0],
        [infoCard.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-20.0],
        [infoCard.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-20.0],

        [infoStack.topAnchor constraintEqualToAnchor:infoCard.topAnchor constant:18.0],
        [infoStack.leadingAnchor constraintEqualToAnchor:infoCard.leadingAnchor constant:18.0],
        [infoStack.trailingAnchor constraintEqualToAnchor:infoCard.trailingAnchor constant:-18.0],
        [infoStack.bottomAnchor constraintEqualToAnchor:infoCard.bottomAnchor constant:-18.0],

        [self.installBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.installBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.installBar.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [hairline.topAnchor constraintEqualToAnchor:self.installBar.contentView.topAnchor],
        [hairline.leadingAnchor constraintEqualToAnchor:self.installBar.contentView.leadingAnchor],
        [hairline.trailingAnchor constraintEqualToAnchor:self.installBar.contentView.trailingAnchor],
        [hairline.heightAnchor constraintEqualToConstant:0.5],

        [self.installButton.topAnchor constraintEqualToAnchor:self.installBar.contentView.topAnchor constant:12.0],
        [self.installButton.leadingAnchor constraintEqualToAnchor:self.installBar.contentView.leadingAnchor constant:20.0],
        [self.installButton.trailingAnchor constraintEqualToAnchor:self.installBar.contentView.trailingAnchor constant:-20.0],
        [self.installButton.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12.0],
        [self.installButton.heightAnchor constraintEqualToConstant:52.0],

        [self.installSpinner.trailingAnchor constraintEqualToAnchor:self.installButton.trailingAnchor constant:-18.0],
        [self.installSpinner.centerYAnchor constraintEqualToAnchor:self.installButton.centerYAnchor]
    ]];

    self.liveBadge.userInteractionEnabled = NO;
    [self loadPreview];
    [self refreshInstalledState];
}

- (void)populateChips {
    for (UIView *view in [self.chipsRow.arrangedSubviews copy]) {
        [self.chipsRow removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NSMutableArray<UILabel *> *chips = [NSMutableArray array];
    if (self.wallpaper.previewURL) {
        [chips addObject:(UILabel *)[TMTheme pillLabelWithText:@"Animated"
                                                         symbol:@"play.circle.fill"
                                                      textColor:UIColor.secondaryLabelColor
                                                backgroundColor:[TMTheme mutedFillColor]]];
    }
    [chips addObject:(UILabel *)[TMTheme pillLabelWithText:@"19.5 : 9"
                                                    symbol:@"aspectratio"
                                                 textColor:UIColor.secondaryLabelColor
                                           backgroundColor:[TMTheme mutedFillColor]]];
    NSString *source = self.wallpaper.source.length > 0 ? self.wallpaper.source : @"Community";
    if (source.length > 12) source = [[source substringToIndex:11] stringByAppendingString:@"…"];
    [chips addObject:(UILabel *)[TMTheme pillLabelWithText:source
                                                    symbol:@"square.stack.3d.up.fill"
                                                 textColor:UIColor.secondaryLabelColor
                                           backgroundColor:[TMTheme mutedFillColor]]];

    for (UILabel *chip in chips) {
        chip.translatesAutoresizingMaskIntoConstraints = NO;
        [self.chipsRow addArrangedSubview:chip];
    }
    UIView *spacer = [[UIView alloc] init];
    spacer.translatesAutoresizingMaskIntoConstraints = NO;
    [spacer setContentHuggingPriority:UILayoutPriorityDefaultLow - 1 forAxis:UILayoutConstraintAxisHorizontal];
    [self.chipsRow addArrangedSubview:spacer];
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
                    TMGIFAnimator *animator = [[TMGIFAnimator alloc] initWithData:data maxPixel:480.0];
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
    self.liveBadge.hidden = YES;
}

#pragma mark - Daemon state

- (void)refreshInstalledState {
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"list", @"sizes": @NO } completion:^(NSDictionary *resp, NSError *error) {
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

- (void)updateInstallButtonAppearance {
    if (self.installed) {
        self.installButton.disabledOpacity = 0.9;
        [self.installButton setGradientColors:@[ [TMTheme successColor], [UIColor colorWithRed:0.13 green:0.62 blue:0.40 alpha:1.0] ]];
        [self.installButton setButtonTitle:@"Installed" symbol:@"checkmark.circle.fill"];
        self.installButton.enabled = NO;
    } else if (self.installing) {
        self.installButton.disabledOpacity = 0.72;
        [self.installButton setGradientColors:[TMTheme accentGradientColors]];
        self.installButton.enabled = NO;
    } else {
        self.installButton.disabledOpacity = 0.55;
        [self.installButton setGradientColors:[TMTheme accentGradientColors]];
        [self.installButton setButtonTitle:@"Install Wallpaper" symbol:@"arrow.down.circle.fill"];
        self.installButton.enabled = YES;
    }
}

- (void)setInstalling:(BOOL)installing {
    _installing = installing;
    if (installing) {
        [self.installSpinner startAnimating];
    } else {
        [self.installSpinner stopAnimating];
    }
    [self updateInstallButtonAppearance];
}

- (void)markInstalled {
    if (self.installed) return;
    self.installed = YES;
    _installing = NO;
    [self.installSpinner stopAnimating];
    [self updateInstallButtonAppearance];
}

- (void)didTapInstall {
    if (self.installing || self.installed) return;
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];
    self.installing = YES;
    [self.installButton setButtonTitle:@"Downloading…" symbol:@"arrow.down.circle"];

    TMCommunityWallpaper *item = self.wallpaper;
    NSString *safeID = item.wallpaperID.length ? item.wallpaperID : NSUUID.UUID.UUIDString;
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"] invertedSet];
    safeID = [[safeID componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@""];
    if (safeID.length == 0) safeID = NSUUID.UUID.UUIDString;

    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"cap-%@.tendies", safeID]];

    __weak typeof(self) weakSelf = self;
    __block NSInteger lastPercent = -1;
    [self.catalog downloadWallpaper:item to:[NSURL fileURLWithPath:tmpPath]
                           progress:^(long long writtenBytes, long long expectedBytes) {
        if (expectedBytes <= 0) return;
        NSInteger percent = (NSInteger)((writtenBytes * 100) / expectedBytes);
        if (percent > 99) percent = 99;
        if (percent == lastPercent) return;
        lastPercent = percent;
        [weakSelf.installButton setButtonTitle:[NSString stringWithFormat:@"Downloading… %ld%%", (long)percent]
                                        symbol:@"arrow.down.circle"];
    } completion:^(NSError *error) {
        TMWallpaperDetailViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        if (error) {
            strongSelf.installing = NO;
            [strongSelf showAlertWithTitle:@"Download Failed" message:error.localizedDescription];
            return;
        }
        [strongSelf.installButton setButtonTitle:@"Checking…" symbol:@"arrow.down.circle"];
        [strongSelf.client sendRequestAsync:@{ @"op": @"probe", @"path": tmpPath }
                                 completion:^(NSDictionary *probeResp, NSError *probeError) {
            TMWallpaperDetailViewController *probeSelf = weakSelf;
            if (!probeSelf) return;
            if (probeError) {
                probeSelf.installing = NO;
                [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
                [probeSelf showAlertWithTitle:@"Check Failed" message:probeError.localizedDescription];
                return;
            }
            if (![probeResp[@"ok"] boolValue]) {
                probeSelf.installing = NO;
                [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
                NSString *why = [probeResp[@"error"] isKindOfClass:NSString.class] ? probeResp[@"error"] : @"Unsupported wallpaper archive.";
                [probeSelf showAlertWithTitle:@"Unsupported Wallpaper" message:why];
                return;
            }
            [probeSelf.installButton setButtonTitle:@"Installing…" symbol:@"arrow.down.circle"];
            [probeSelf.client sendRequestAsync:@{ @"op": @"install", @"path": tmpPath, @"name": item.name }
                                 completion:^(NSDictionary *resp, NSError *clientError) {
            TMWallpaperDetailViewController *s = weakSelf;
            if (!s) return;
            [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
            if (clientError) {
                s.installing = NO;
                [s showAlertWithTitle:@"Install Failed" message:clientError.localizedDescription];
                return;
            }
            if (![resp[@"ok"] boolValue]) {
                s.installing = NO;
                NSString *message = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.";
                [s showAlertWithTitle:@"Install Failed" message:message];
                return;
            }
            NSDictionary *record = [resp[@"record"] isKindOfClass:NSDictionary.class] ? resp[@"record"] : @{};
            NSNumber *count = [record[@"descriptorCount"] isKindOfClass:NSNumber.class] ? record[@"descriptorCount"] : @1;
            NSMutableString *message = [NSMutableString stringWithFormat:
                @"“%@” is installed — %@ descriptor%@ added to PosterBoard.\n\nPosterBoard was restarted. If it does not show up under Add New Wallpaper → Collections, tap Refresh Collections in the … menu or respring.",
                item.name, count, count.integerValue == 1 ? @"" : @"s"];
            NSArray *warnings = [resp[@"warnings"] isKindOfClass:NSArray.class] ? resp[@"warnings"] : nil;
            if (warnings.count > 0) {
                [message appendFormat:@"\n\nNotes:\n%@", [warnings componentsJoinedByString:@"\n"]];
            }
            NSArray *probeWarnings = [probeResp[@"warnings"] isKindOfClass:NSArray.class] ? probeResp[@"warnings"] : nil;
            if (probeWarnings.count > 0) {
                [message appendFormat:@"\n\nPreflight Notes:\n%@", [probeWarnings componentsJoinedByString:@"\n"]];
            }
            [s markInstalled];
            [[NSNotificationCenter defaultCenter] postNotificationName:TMInstalledWallpapersDidChangeNotification object:nil];
            [s showAlertWithTitle:@"Installed" message:message offerRespring:YES];
        }];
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

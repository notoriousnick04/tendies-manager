#import "TMCommunityViewController.h"
#import "TMCommunityCatalog.h"
#import "TMImageCache.h"
#import "TMWallpaperDetailViewController.h"
#import "TMClient.h"
#import "TMTheme.h"

NSNotificationName const TMInstalledWallpapersDidChangeNotification = @"TMInstalledWallpapersDidChangeNotification";

static const CGFloat kCommunityPreviewAspect = 19.5 / 9.0;
static const CGFloat kCommunityCardInset = 6.0;
static const CGFloat kCommunityLabelHeight = 56.0;

static UIImage *TMCommunityPlaceholderImage(void) {
    static UIImage *image = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        image = [TMTheme placeholderPosterImageWithSize:CGSizeMake(240.0, 111.0)];
    });
    return image;
}

#pragma mark - Cell

@interface TMCommunityCell : UICollectionViewCell
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) UIImageView *previewView;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UIVisualEffectView *playBadge;
@property (nonatomic, strong) UILabel *installedBadge;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *creatorLabel;
@property (nonatomic, copy, nullable) NSString *requestedURL;
@property (nonatomic, strong, nullable) id<TMImageLoadTask> previewTask;
- (void)configureWithWallpaper:(TMCommunityWallpaper *)wallpaper installed:(BOOL)installed;
- (void)stopLoadingPreview;
@end

@implementation TMCommunityCell

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _cardView = [[UIView alloc] init];
        _cardView.translatesAutoresizingMaskIntoConstraints = NO;
        _cardView.backgroundColor = [TMTheme cardColor];
        _cardView.layer.cornerRadius = 20.0;
        _cardView.layer.cornerCurve = kCACornerCurveContinuous;
        _cardView.layer.borderWidth = 0.5;
        _cardView.layer.borderColor = [TMTheme cardStrokeColor].CGColor;
        [self.contentView addSubview:_cardView];

        _previewView = [[UIImageView alloc] init];
        _previewView.translatesAutoresizingMaskIntoConstraints = NO;
        _previewView.contentMode = UIViewContentModeScaleAspectFill;
        _previewView.backgroundColor = [UIColor colorWithWhite:0.12 alpha:1.0];
        _previewView.layer.cornerRadius = 15.0;
        _previewView.layer.cornerCurve = kCACornerCurveContinuous;
        _previewView.clipsToBounds = YES;
        _previewView.image = TMCommunityPlaceholderImage();
        [_cardView addSubview:_previewView];

        _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        _spinner.translatesAutoresizingMaskIntoConstraints = NO;
        _spinner.color = UIColor.whiteColor;
        _spinner.hidesWhenStopped = YES;
        [_previewView addSubview:_spinner];

        _playBadge = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        _playBadge.translatesAutoresizingMaskIntoConstraints = NO;
        _playBadge.layer.cornerRadius = 15.0;
        _playBadge.layer.cornerCurve = kCACornerCurveContinuous;
        _playBadge.clipsToBounds = YES;
        UIImageView *playIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"play.fill"
                                                                               withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11.0 weight:UIImageSymbolWeightBold]]];
        playIcon.translatesAutoresizingMaskIntoConstraints = NO;
        playIcon.tintColor = UIColor.whiteColor;
        [_playBadge.contentView addSubview:playIcon];
        [NSLayoutConstraint activateConstraints:@[
            [_playBadge.widthAnchor constraintEqualToConstant:30.0],
            [_playBadge.heightAnchor constraintEqualToConstant:30.0],
            [playIcon.centerXAnchor constraintEqualToAnchor:_playBadge.contentView.centerXAnchor constant:1.0],
            [playIcon.centerYAnchor constraintEqualToAnchor:_playBadge.contentView.centerYAnchor]
        ]];
        [_previewView addSubview:_playBadge];

        _installedBadge = [TMTheme pillLabelWithText:@"Installed"
                                              symbol:@"checkmark.circle.fill"
                                           textColor:UIColor.whiteColor
                                     backgroundColor:[TMTheme successColor]];
        _installedBadge.translatesAutoresizingMaskIntoConstraints = NO;
        _installedBadge.hidden = YES;
        _installedBadge.layer.shadowColor = UIColor.blackColor.CGColor;
        _installedBadge.layer.shadowOpacity = 0.18;
        _installedBadge.layer.shadowRadius = 4.0;
        _installedBadge.layer.shadowOffset = CGSizeMake(0.0, 2.0);
        [_previewView addSubview:_installedBadge];

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _nameLabel.font = [TMTheme roundedFontOfSize:15 weight:UIFontWeightSemibold];
        _nameLabel.textColor = UIColor.labelColor;
        _nameLabel.numberOfLines = 1;
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        _creatorLabel = [[UILabel alloc] init];
        _creatorLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _creatorLabel.font = [TMTheme roundedFontOfSize:12 weight:UIFontWeightMedium];
        _creatorLabel.textColor = UIColor.secondaryLabelColor;
        _creatorLabel.numberOfLines = 1;
        _creatorLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        [_cardView addSubview:_nameLabel];
        [_cardView addSubview:_creatorLabel];

        [NSLayoutConstraint activateConstraints:@[
            [_cardView.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
            [_cardView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
            [_cardView.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
            [_cardView.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor],

            [_previewView.topAnchor constraintEqualToAnchor:_cardView.topAnchor constant:kCommunityCardInset],
            [_previewView.leadingAnchor constraintEqualToAnchor:_cardView.leadingAnchor constant:kCommunityCardInset],
            [_previewView.trailingAnchor constraintEqualToAnchor:_cardView.trailingAnchor constant:-kCommunityCardInset],
            [_previewView.heightAnchor constraintEqualToAnchor:_previewView.widthAnchor multiplier:kCommunityPreviewAspect],

            [_spinner.centerXAnchor constraintEqualToAnchor:_previewView.centerXAnchor],
            [_spinner.centerYAnchor constraintEqualToAnchor:_previewView.centerYAnchor],

            [_playBadge.trailingAnchor constraintEqualToAnchor:_previewView.trailingAnchor constant:-8.0],
            [_playBadge.bottomAnchor constraintEqualToAnchor:_previewView.bottomAnchor constant:-8.0],

            [_installedBadge.trailingAnchor constraintEqualToAnchor:_previewView.trailingAnchor constant:-8.0],
            [_installedBadge.topAnchor constraintEqualToAnchor:_previewView.topAnchor constant:8.0],

            [_nameLabel.topAnchor constraintEqualToAnchor:_previewView.bottomAnchor constant:8.0],
            [_nameLabel.leadingAnchor constraintEqualToAnchor:_cardView.leadingAnchor constant:10.0],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:_cardView.trailingAnchor constant:-10.0],

            [_creatorLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:2.0],
            [_creatorLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_creatorLabel.trailingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor]
        ]];
    }
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    [self stopLoadingPreview];
    self.requestedURL = nil;
    self.nameLabel.text = nil;
    self.creatorLabel.text = nil;
    self.previewView.image = TMCommunityPlaceholderImage();
    self.installedBadge.hidden = YES;
    self.contentView.transform = CGAffineTransformIdentity;
    self.contentView.alpha = 1.0;
}

- (void)stopLoadingPreview {
    [self.previewTask cancel];
    self.previewTask = nil;
    [self.spinner stopAnimating];
}

- (void)configureWithWallpaper:(TMCommunityWallpaper *)wallpaper installed:(BOOL)installed {
    [self stopLoadingPreview];
    self.nameLabel.text = wallpaper.name;
    NSString *creator = wallpaper.creator.length ? wallpaper.creator : @"unknown";
    NSString *source = wallpaper.sourceName.length ? wallpaper.sourceName : @"Community";
    self.creatorLabel.text = [NSString stringWithFormat:@"%@ · %@", creator, source];
    self.installedBadge.hidden = !installed;
    self.playBadge.hidden = (wallpaper.previewURL == nil);
    self.previewView.image = TMCommunityPlaceholderImage();

    if (!wallpaper.previewURL) return;
    NSString *urlString = wallpaper.previewURL.absoluteString;
    self.requestedURL = urlString;
    [self.spinner startAnimating];
    __weak typeof(self) weakSelf = self;
    self.previewTask = [[TMImageCache sharedCache] loadPosterAtURL:wallpaper.previewURL completion:^(UIImage *image) {
        TMCommunityCell *cell = weakSelf;
        if (!cell || ![cell.requestedURL isEqualToString:urlString]) return;
        [cell.spinner stopAnimating];
        if (image) {
            cell.previewView.image = image;
        }
    }];
}

@end

#pragma mark - Section Header

@interface TMCommunitySectionHeader : UICollectionReusableView
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *countLabel;
- (void)configureWithCount:(NSUInteger)count;
@end

@implementation TMCommunitySectionHeader

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _titleLabel = [[UILabel alloc] init];
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _titleLabel.font = [TMTheme roundedFontOfSize:18 weight:UIFontWeightBold];
        _titleLabel.textColor = UIColor.labelColor;
        _titleLabel.text = @"Latest Wallpapers";

        _countLabel = [[UILabel alloc] init];
        _countLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _countLabel.font = [TMTheme roundedFontOfSize:12 weight:UIFontWeightSemibold];
        _countLabel.textColor = UIColor.secondaryLabelColor;
        _countLabel.textAlignment = NSTextAlignmentRight;

        [self addSubview:_titleLabel];
        [self addSubview:_countLabel];
        [NSLayoutConstraint activateConstraints:@[
            [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:4.0],
            [_titleLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-6.0],
            [_countLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-4.0],
            [_countLabel.firstBaselineAnchor constraintEqualToAnchor:_titleLabel.firstBaselineAnchor],
            [_countLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_titleLabel.trailingAnchor constant:8.0]
        ]];
    }
    return self;
}

- (void)configureWithCount:(NSUInteger)count {
    self.countLabel.text = [NSString stringWithFormat:@"%lu pack%@", (unsigned long)count, count == 1 ? @"" : @"s"];
}

@end

#pragma mark - Controller

@interface TMCommunityViewController () <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UISearchResultsUpdating>
@property (nonatomic, strong) TMCommunityCatalog *catalog;
@property (nonatomic, strong) TMClient *client;
@property (nonatomic, copy) NSArray<TMCommunityWallpaper *> *allItems;
@property (nonatomic, copy) NSArray<TMCommunityWallpaper *> *visibleItems;
@property (nonatomic, copy) NSSet<NSString *> *installedNames;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, assign) BOOL loadedOnce;
@property (nonatomic, copy, nullable) NSString *loadError;

@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UIRefreshControl *refreshControl;
@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, strong) UISegmentedControl *filterControl;
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, NSString *> *> *catalogSources;
@property (nonatomic, strong) UIView *emptyContainer;
@property (nonatomic, strong) UIImageView *emptyIconView;
@property (nonatomic, strong) UIActivityIndicatorView *emptySpinner;
@property (nonatomic, strong) UILabel *emptyTitleLabel;
@property (nonatomic, strong) UILabel *emptyMessageLabel;
@property (nonatomic, strong) UIButton *emptyRetryButton;
@end

@implementation TMCommunityViewController

- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _catalog = [TMCommunityCatalog sharedCatalog];
        _client = [TMClient sharedClient];
        _allItems = @[];
        _visibleItems = @[];
        _installedNames = [NSSet set];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Community";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;

    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.minimumInteritemSpacing = 12.0;
    layout.minimumLineSpacing = 16.0;
    layout.sectionInset = UIEdgeInsetsMake(4, 16, 32, 16);

    self.collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    self.collectionView.translatesAutoresizingMaskIntoConstraints = NO;
    self.collectionView.backgroundColor = UIColor.clearColor;
    self.collectionView.alwaysBounceVertical = YES;
    self.collectionView.dataSource = self;
    self.collectionView.delegate = self;
    self.collectionView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.collectionView registerClass:[TMCommunityCell class] forCellWithReuseIdentifier:@"TMCommunityCell"];
    [self.collectionView registerClass:[TMCommunitySectionHeader class]
            forSupplementaryViewOfKind:UICollectionElementKindSectionHeader
                   withReuseIdentifier:@"TMCommunitySectionHeader"];
    [self.view addSubview:self.collectionView];

    self.refreshControl = [[UIRefreshControl alloc] init];
    self.refreshControl.tintColor = [TMTheme accentColor];
    [self.refreshControl addTarget:self action:@selector(fetchCatalog) forControlEvents:UIControlEventValueChanged];
    self.collectionView.refreshControl = self.refreshControl;

    self.catalogSources = self.catalog.sources ?: @[];
    NSMutableArray<NSString *> *filterItems = [NSMutableArray arrayWithObjects:@"All", @"Installed", nil];
    for (NSDictionary<NSString *, NSString *> *source in self.catalogSources) {
        NSString *name = source[@"name"];
        if (name.length) [filterItems addObject:name];
    }
    self.filterControl = [[UISegmentedControl alloc] initWithItems:filterItems];
    self.filterControl.translatesAutoresizingMaskIntoConstraints = NO;
    self.filterControl.selectedSegmentIndex = 0;
    self.filterControl.selectedSegmentTintColor = [TMTheme accentColor];
    self.filterControl.backgroundColor = [TMTheme mutedFillColor];
    [self.filterControl setTitleTextAttributes:@{
        NSForegroundColorAttributeName: UIColor.secondaryLabelColor,
        NSFontAttributeName: [TMTheme roundedFontOfSize:13 weight:UIFontWeightSemibold]
    } forState:UIControlStateNormal];
    [self.filterControl setTitleTextAttributes:@{
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSFontAttributeName: [TMTheme roundedFontOfSize:13 weight:UIFontWeightSemibold]
    } forState:UIControlStateSelected];
    [self.filterControl addTarget:self action:@selector(filterChanged) forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:self.filterControl];

    [NSLayoutConstraint activateConstraints:@[
        [self.filterControl.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:4.0],
        [self.filterControl.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16.0],
        [self.filterControl.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],
        [self.filterControl.heightAnchor constraintEqualToConstant:36.0],

        [self.collectionView.topAnchor constraintEqualToAnchor:self.filterControl.bottomAnchor constant:4.0],
        [self.collectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.collectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.collectionView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
    ]];

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.searchController.searchBar.placeholder = @"Search wallpapers or creators";
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = YES;
    self.definesPresentationContext = YES;

    [self buildEmptyState];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(installedWallpapersChanged)
                                                 name:TMInstalledWallpapersDidChangeNotification
                                               object:nil];

    // Paint the last catalog right away; the fresh fetch swaps it in later.
    NSArray<TMCommunityWallpaper *> *cached = [self.catalog cachedWallpapers];
    if (cached.count > 0) {
        self.allItems = cached;
        [self applyFilter];
    }
    [self updateEmptyState];
}

- (void)buildEmptyState {
    self.emptyContainer = [[UIView alloc] initWithFrame:CGRectZero];
    self.emptyContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.emptyContainer];

    self.emptyIconView = [[UIImageView alloc] init];
    self.emptyIconView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.emptyContainer addSubview:self.emptyIconView];

    self.emptySpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    self.emptySpinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.emptySpinner.color = [TMTheme accentColor];
    self.emptySpinner.hidesWhenStopped = YES;
    [self.emptyContainer addSubview:self.emptySpinner];

    self.emptyTitleLabel = [[UILabel alloc] init];
    self.emptyTitleLabel.font = [TMTheme roundedFontOfSize:20 weight:UIFontWeightBold];
    self.emptyTitleLabel.textColor = UIColor.labelColor;
    self.emptyTitleLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyTitleLabel.numberOfLines = 0;

    self.emptyMessageLabel = [[UILabel alloc] init];
    self.emptyMessageLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    self.emptyMessageLabel.textColor = UIColor.secondaryLabelColor;
    self.emptyMessageLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyMessageLabel.numberOfLines = 0;

    UIButtonConfiguration *retryConfig = [UIButtonConfiguration tintedButtonConfiguration];
    retryConfig.title = @"Try Again";
    retryConfig.image = [UIImage systemImageNamed:@"arrow.clockwise"];
    retryConfig.imagePadding = 6.0;
    retryConfig.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    retryConfig.baseForegroundColor = [TMTheme accentColor];
    retryConfig.baseBackgroundColor = [[TMTheme accentColor] colorWithAlphaComponent:0.14];
    retryConfig.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary<NSAttributedStringKey, id> *out = [incoming mutableCopy];
        out[NSFontAttributeName] = [TMTheme roundedFontOfSize:15 weight:UIFontWeightSemibold];
        return out;
    };
    self.emptyRetryButton = [UIButton buttonWithConfiguration:retryConfig primaryAction:nil];
    self.emptyRetryButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.emptyRetryButton addTarget:self action:@selector(fetchCatalog) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.emptyIconView, self.emptyTitleLabel, self.emptyMessageLabel, self.emptyRetryButton
    ]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 10.0;
    [stack setCustomSpacing:14.0 afterView:self.emptyMessageLabel];
    [self.emptyContainer addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [self.emptyContainer.topAnchor constraintEqualToAnchor:self.collectionView.topAnchor],
        [self.emptyContainer.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.emptyContainer.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.emptyContainer.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [self.emptySpinner.centerXAnchor constraintEqualToAnchor:self.emptyIconView.centerXAnchor],
        [self.emptySpinner.centerYAnchor constraintEqualToAnchor:self.emptyIconView.centerYAnchor],

        [stack.centerYAnchor constraintEqualToAnchor:self.emptyContainer.centerYAnchor constant:-50.0],
        [stack.centerXAnchor constraintEqualToAnchor:self.emptyContainer.centerXAnchor],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.emptyContainer.leadingAnchor constant:32.0],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.emptyContainer.trailingAnchor constant:-32.0],
        [self.emptyIconView.widthAnchor constraintEqualToConstant:68.0],
        [self.emptyIconView.heightAnchor constraintEqualToConstant:68.0],
        [self.emptyRetryButton.widthAnchor constraintGreaterThanOrEqualToConstant:150.0],
        [self.emptyRetryButton.heightAnchor constraintEqualToConstant:42.0]
    ]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.navigationController.navigationBar.prefersLargeTitles = YES;
    [self refreshInstalledNames];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!self.loadedOnce) {
        self.loadedOnce = YES;
        [self fetchCatalog];
    }
}

- (void)installedWallpapersChanged {
    [self refreshInstalledNames];
}

#pragma mark - Data

- (void)refreshInstalledNames {
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"list", @"sizes": @NO } completion:^(NSDictionary *resp, NSError *error) {
        TMCommunityViewController *strongSelf = weakSelf;
        if (!strongSelf || error || ![resp[@"ok"] boolValue]) return;
        NSArray *items = [resp[@"items"] isKindOfClass:NSArray.class] ? resp[@"items"] : nil;
        if (![items isKindOfClass:NSArray.class]) return;
        NSMutableSet<NSString *> *names = [NSMutableSet set];
        for (NSDictionary *item in items) {
            if ([item isKindOfClass:NSDictionary.class] && [item[@"name"] isKindOfClass:NSString.class]) {
                [names addObject:item[@"name"]];
            }
        }
        if ([names isEqualToSet:strongSelf.installedNames]) return;
        strongSelf.installedNames = names;
        [strongSelf applyFilter];
        [strongSelf updateEmptyState];
    }];
}

- (void)fetchCatalog {
    self.loading = YES;
    [self.refreshControl beginRefreshing];
    [self updateEmptyState];
    __weak typeof(self) weakSelf = self;
    [self.catalog fetchWithCompletion:^(NSArray<TMCommunityWallpaper *> *items, NSError *error) {
        TMCommunityViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.loading = NO;
        [strongSelf.refreshControl endRefreshing];
        if (items) {
            strongSelf.allItems = items;
            strongSelf.loadError = nil;
        } else if (strongSelf.allItems.count == 0) {
            strongSelf.loadError = error.localizedDescription;
        }
        [strongSelf applyFilter];
        [strongSelf updateEmptyState];
    }];
}

- (void)filterChanged {
    [self applyFilter];
    [self updateEmptyState];
    UISelectionFeedbackGenerator *haptic = [[UISelectionFeedbackGenerator alloc] init];
    [haptic selectionChanged];
}

- (void)applyFilter {
    NSString *query = self.searchController.searchBar.text;
    query = [query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSInteger segment = self.filterControl.selectedSegmentIndex;
    BOOL installedOnly = (segment == 1);
    NSString *sourceKey = nil;
    if (segment >= 2) {
        NSUInteger sourceIndex = (NSUInteger)(segment - 2);
        if (sourceIndex < self.catalogSources.count) sourceKey = self.catalogSources[sourceIndex][@"key"];
    }
    if (query.length == 0 && !installedOnly && sourceKey.length == 0) {
        self.visibleItems = self.allItems;
    } else {
        NSMutableArray<TMCommunityWallpaper *> *filtered = [NSMutableArray array];
        for (TMCommunityWallpaper *item in self.allItems) {
            if (installedOnly && ![self.installedNames containsObject:item.name]) continue;
            if (sourceKey.length > 0 && ![item.sourceKey isEqualToString:sourceKey]) continue;
            if (query.length > 0 &&
                [item.name rangeOfString:query options:NSCaseInsensitiveSearch].location == NSNotFound &&
                [item.creator rangeOfString:query options:NSCaseInsensitiveSearch].location == NSNotFound &&
                [item.summary rangeOfString:query options:NSCaseInsensitiveSearch].location == NSNotFound &&
                [item.sourceName rangeOfString:query options:NSCaseInsensitiveSearch].location == NSNotFound) {
                continue;
            }
            [filtered addObject:item];
        }
        self.visibleItems = filtered;
    }
    [self.collectionView reloadData];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [self applyFilter];
    [self updateEmptyState];
}

- (void)updateEmptyState {
    NSString *title = nil;
    NSString *message = nil;
    NSString *symbol = @"sparkles";
    BOOL warning = NO;
    BOOL retry = NO;
    BOOL loading = NO;

    if (self.loading && self.allItems.count == 0) {
        loading = YES;
        title = @"Loading Community…";
        message = @"Fetching the latest wallpaper packs.";
    } else if (self.loadError.length > 0 && self.allItems.count == 0) {
        title = @"Catalog Unreachable";
        message = [NSString stringWithFormat:@"%@\n\nPull down or tap Try Again.", self.loadError];
        symbol = @"wifi.exclamationmark";
        warning = YES;
        retry = YES;
    } else if (self.visibleItems.count == 0 && self.allItems.count > 0) {
        title = @"Nothing Matches";
        if (self.filterControl.selectedSegmentIndex == 1 && self.searchController.searchBar.text.length == 0) {
            message = @"No installed packs found. Install one from the All tab to see it here.";
        } else if (self.filterControl.selectedSegmentIndex >= 2 && self.searchController.searchBar.text.length == 0) {
            message = @"No wallpapers from this source yet. Try All or pull down to refresh.";
        } else {
            message = @"No wallpapers match that search. Try a different name or creator.";
        }
        symbol = @"magnifyingglass";
    } else if (self.allItems.count == 0) {
        title = @"No Wallpapers Yet";
        message = @"The community catalog is empty right now. Pull down to refresh.";
        symbol = @"sparkles";
        retry = YES;
    }

    BOOL empty = (title != nil);
    self.emptyContainer.hidden = !empty;
    self.collectionView.hidden = empty && !loading;
    if (!empty) return;

    self.emptyTitleLabel.text = title;
    self.emptyMessageLabel.text = message;
    self.emptyMessageLabel.hidden = (message.length == 0);
    self.emptyRetryButton.hidden = !retry;
    self.emptySpinner.hidden = !loading;
    self.emptyIconView.alpha = loading ? 0.0 : 1.0;
    if (loading) {
        [self.emptySpinner startAnimating];
    } else {
        [self.emptySpinner stopAnimating];
        NSArray<UIColor *> *colors = warning
            ? @[ UIColor.systemOrangeColor, UIColor.systemRedColor ]
            : [TMTheme accentGradientColors];
        self.emptyIconView.image = [TMTheme iconTileWithSymbol:symbol size:68.0 colors:colors cornerRadius:21.0];
    }
}

#pragma mark - Collection view

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)self.visibleItems.count;
}

- (__kindof UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                           cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    TMCommunityCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"TMCommunityCell" forIndexPath:indexPath];
    if (indexPath.item < (NSInteger)self.visibleItems.count) {
        TMCommunityWallpaper *item = self.visibleItems[indexPath.item];
        [cell configureWithWallpaper:item installed:[self.installedNames containsObject:item.name]];
    }
    return cell;
}

- (UICollectionReusableView *)collectionView:(UICollectionView *)collectionView
           viewForSupplementaryElementOfKind:(NSString *)kind
                                 atIndexPath:(NSIndexPath *)indexPath {
    if (![kind isEqualToString:UICollectionElementKindSectionHeader]) return nil;
    TMCommunitySectionHeader *header = [collectionView dequeueReusableSupplementaryViewOfKind:kind
                                                                          withReuseIdentifier:@"TMCommunitySectionHeader"
                                                                                 forIndexPath:indexPath];
    [header configureWithCount:self.visibleItems.count];
    return header;
}

- (CGSize)collectionView:(UICollectionView *)collectionView
                    layout:(UICollectionViewLayout *)collectionViewLayout
referenceSizeForHeaderInSection:(NSInteger)section {
    return CGSizeMake(collectionView.bounds.size.width, 38.0);
}

- (CGSize)collectionView:(UICollectionView *)collectionView
                    layout:(UICollectionViewLayout *)collectionViewLayout
    sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat available = self.view.bounds.size.width - 16.0 * 2 - 12.0;
    CGFloat width = floor(available / 2.0);
    CGFloat previewWidth = width - kCommunityCardInset * 2;
    CGFloat previewHeight = ceil(previewWidth * kCommunityPreviewAspect);
    return CGSizeMake(width, previewHeight + kCommunityCardInset + kCommunityLabelHeight);
}

- (void)collectionView:(UICollectionView *)collectionView didHighlightItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell = [collectionView cellForItemAtIndexPath:indexPath];
    if (!cell) return;
    [UIView animateWithDuration:0.14 animations:^{
        cell.contentView.transform = CGAffineTransformMakeScale(0.96, 0.96);
        cell.contentView.alpha = 0.86;
    }];
}

- (void)collectionView:(UICollectionView *)collectionView didUnhighlightItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell = [collectionView cellForItemAtIndexPath:indexPath];
    if (!cell) return;
    [UIView animateWithDuration:0.22 animations:^{
        cell.contentView.transform = CGAffineTransformIdentity;
        cell.contentView.alpha = 1.0;
    }];
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.item >= (NSInteger)self.visibleItems.count) return;
    TMCommunityWallpaper *item = self.visibleItems[indexPath.item];
    TMWallpaperDetailViewController *detail = [[TMWallpaperDetailViewController alloc] initWithWallpaper:item];
    [self.navigationController pushViewController:detail animated:YES];
}

@end

#import "TMCommunityViewController.h"
#import "TMCommunityCatalog.h"
#import "TMImageCache.h"
#import "TMWallpaperDetailViewController.h"
#import "TMClient.h"

NSNotificationName const TMInstalledWallpapersDidChangeNotification = @"TMInstalledWallpapersDidChangeNotification";

static const CGFloat kCommunityPreviewAspect = 19.5 / 9.0;
static const CGFloat kCommunityLabelHeight = 48.0;

@interface TMCommunityCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *previewView;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UIImageView *playBadge;
@property (nonatomic, strong) UIImageView *installedBadge;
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
        _previewView = [[UIImageView alloc] init];
        _previewView.translatesAutoresizingMaskIntoConstraints = NO;
        _previewView.contentMode = UIViewContentModeScaleAspectFill;
        _previewView.backgroundColor = UIColor.secondarySystemBackgroundColor;
        _previewView.layer.cornerRadius = 16;
        _previewView.clipsToBounds = YES;
        _previewView.layer.borderWidth = 0.5;
        _previewView.layer.borderColor = UIColor.separatorColor.CGColor;

        _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        _spinner.translatesAutoresizingMaskIntoConstraints = NO;
        _spinner.hidesWhenStopped = YES;

        _playBadge = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"play.fill"]];
        _playBadge.translatesAutoresizingMaskIntoConstraints = NO;
        _playBadge.tintColor = UIColor.whiteColor;
        _playBadge.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
        _playBadge.contentMode = UIViewContentModeCenter;
        _playBadge.layer.cornerRadius = 14;
        _playBadge.clipsToBounds = YES;

        _installedBadge = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark.circle.fill"]];
        _installedBadge.translatesAutoresizingMaskIntoConstraints = NO;
        _installedBadge.tintColor = UIColor.whiteColor;
        _installedBadge.backgroundColor = UIColor.systemBlueColor;
        _installedBadge.contentMode = UIViewContentModeCenter;
        _installedBadge.layer.cornerRadius = 13;
        _installedBadge.clipsToBounds = YES;
        _installedBadge.hidden = YES;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _nameLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        _nameLabel.textColor = UIColor.labelColor;
        _nameLabel.numberOfLines = 1;
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        _creatorLabel = [[UILabel alloc] init];
        _creatorLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _creatorLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
        _creatorLabel.textColor = UIColor.secondaryLabelColor;
        _creatorLabel.numberOfLines = 1;
        _creatorLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        [self.contentView addSubview:_previewView];
        [_previewView addSubview:_spinner];
        [_previewView addSubview:_playBadge];
        [_previewView addSubview:_installedBadge];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_creatorLabel];

        [NSLayoutConstraint activateConstraints:@[
            [_previewView.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
            [_previewView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
            [_previewView.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
            [_previewView.heightAnchor constraintEqualToAnchor:_previewView.widthAnchor multiplier:kCommunityPreviewAspect],

            [_spinner.centerXAnchor constraintEqualToAnchor:_previewView.centerXAnchor],
            [_spinner.centerYAnchor constraintEqualToAnchor:_previewView.centerYAnchor],

            [_playBadge.widthAnchor constraintEqualToConstant:28],
            [_playBadge.heightAnchor constraintEqualToConstant:28],
            [_playBadge.trailingAnchor constraintEqualToAnchor:_previewView.trailingAnchor constant:-8],
            [_playBadge.bottomAnchor constraintEqualToAnchor:_previewView.bottomAnchor constant:-8],

            [_installedBadge.widthAnchor constraintEqualToConstant:26],
            [_installedBadge.heightAnchor constraintEqualToConstant:26],
            [_installedBadge.trailingAnchor constraintEqualToAnchor:_previewView.trailingAnchor constant:-8],
            [_installedBadge.topAnchor constraintEqualToAnchor:_previewView.topAnchor constant:8],

            [_nameLabel.topAnchor constraintEqualToAnchor:_previewView.bottomAnchor constant:6],
            [_nameLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:2],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-2],

            [_creatorLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:1],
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
    self.previewView.image = nil;
    self.installedBadge.hidden = YES;
}

- (void)stopLoadingPreview {
    [self.previewTask cancel];
    self.previewTask = nil;
    [self.spinner stopAnimating];
}

- (void)configureWithWallpaper:(TMCommunityWallpaper *)wallpaper installed:(BOOL)installed {
    [self stopLoadingPreview];
    self.nameLabel.text = wallpaper.name;
    self.creatorLabel.text = [@"by " stringByAppendingString:wallpaper.creator];
    self.installedBadge.hidden = !installed;
    self.playBadge.hidden = (wallpaper.previewURL == nil);
    self.previewView.image = nil;

    if (!wallpaper.previewURL) return;
    NSString *urlString = wallpaper.previewURL.absoluteString;
    self.requestedURL = urlString;
    [self.spinner startAnimating];
    __weak typeof(self) weakSelf = self;
    self.previewTask = [[TMImageCache sharedCache] loadPosterAtURL:wallpaper.previewURL completion:^(UIImage *image) {
        TMCommunityCell *cell = weakSelf;
        if (!cell || ![cell.requestedURL isEqualToString:urlString]) return;
        [cell.spinner stopAnimating];
        if (image) cell.previewView.image = image;
    }];
}

@end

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
@property (nonatomic, strong) UILabel *emptyLabel;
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
    layout.minimumInteritemSpacing = 12;
    layout.minimumLineSpacing = 18;
    layout.sectionInset = UIEdgeInsetsMake(12, 14, 28, 14);

    self.collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    self.collectionView.translatesAutoresizingMaskIntoConstraints = NO;
    self.collectionView.backgroundColor = UIColor.clearColor;
    self.collectionView.alwaysBounceVertical = YES;
    self.collectionView.dataSource = self;
    self.collectionView.delegate = self;
    self.collectionView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.collectionView registerClass:[TMCommunityCell class] forCellWithReuseIdentifier:@"TMCommunityCell"];
    [self.view addSubview:self.collectionView];

    [NSLayoutConstraint activateConstraints:@[
        [self.collectionView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.collectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.collectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.collectionView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
    ]];

    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(fetchCatalog) forControlEvents:UIControlEventValueChanged];
    self.collectionView.refreshControl = self.refreshControl;

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.searchController.searchBar.placeholder = @"Search wallpapers or creators";
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = YES;
    self.definesPresentationContext = YES;

    self.emptyLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    self.emptyLabel.textColor = UIColor.secondaryLabelColor;
    [self.view addSubview:self.emptyLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.emptyLabel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:-40],
        [self.emptyLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:32],
        [self.emptyLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-32]
    ]];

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
    [self.client sendRequestAsync:@{ @"op": @"list" } completion:^(NSDictionary *resp, NSError *error) {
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
        [strongSelf.collectionView reloadData];
    }];
}

- (void)fetchCatalog {
    self.loading = YES;
    [self.refreshControl beginRefreshing];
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

- (void)applyFilter {
    NSString *query = self.searchController.searchBar.text;
    query = [query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (query.length == 0) {
        self.visibleItems = self.allItems;
    } else {
        NSMutableArray<TMCommunityWallpaper *> *filtered = [NSMutableArray array];
        for (TMCommunityWallpaper *item in self.allItems) {
            if ([item.name rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [item.creator rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [item.summary rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound) {
                [filtered addObject:item];
            }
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
    NSString *text = nil;
    if (self.loading && self.allItems.count == 0) {
        text = @"Loading community wallpapers…";
    } else if (self.loadError.length > 0 && self.allItems.count == 0) {
        text = [NSString stringWithFormat:@"Couldn't load the community catalog.\n\n%@\n\nPull down to retry.", self.loadError];
    } else if (self.visibleItems.count == 0 && self.allItems.count > 0) {
        text = @"No wallpapers match that search.";
    } else if (self.allItems.count == 0) {
        text = @"No community wallpapers available right now. Pull down to retry.";
    }
    self.emptyLabel.text = text;
    self.emptyLabel.hidden = (text == nil);
    self.collectionView.hidden = (text != nil && !self.loading);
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

- (CGSize)collectionView:(UICollectionView *)collectionView
                    layout:(UICollectionViewLayout *)collectionViewLayout
    sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat available = self.view.bounds.size.width - 14 * 2 - 12;
    CGFloat width = floor(available / 2.0);
    return CGSizeMake(width, ceil(width * kCommunityPreviewAspect) + kCommunityLabelHeight);
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.item >= (NSInteger)self.visibleItems.count) return;
    TMCommunityWallpaper *item = self.visibleItems[indexPath.item];
    TMWallpaperDetailViewController *detail = [[TMWallpaperDetailViewController alloc] initWithWallpaper:item];
    [self.navigationController pushViewController:detail animated:YES];
}

@end

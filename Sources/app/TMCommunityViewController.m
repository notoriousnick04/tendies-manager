#import "TMCommunityViewController.h"
#import "TMCommunityCatalog.h"
#import "TMImageCache.h"
#import "TMWallpaperDetailViewController.h"

NSNotificationName const TMInstalledWallpapersDidChangeNotification = @"TMInstalledWallpapersDidChangeNotification";

@interface TMCommunityCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *previewView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *creatorLabel;
@property (nonatomic, copy, nullable) NSString *requestedURL;
@property (nonatomic, strong, nullable) id<TMImageLoadTask> previewTask;
- (void)configureWithWallpaper:(TMCommunityWallpaper *)wallpaper;
- (void)stopAnimatingPreview;
@end

@implementation TMCommunityCell

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _previewView = [[UIImageView alloc] init];
        _previewView.translatesAutoresizingMaskIntoConstraints = NO;
        _previewView.contentMode = UIViewContentModeScaleAspectFit;
        _previewView.backgroundColor = UIColor.secondarySystemBackgroundColor;
        _previewView.layer.cornerRadius = 14;
        _previewView.clipsToBounds = YES;
        _previewView.layer.borderWidth = 0.5;
        _previewView.layer.borderColor = UIColor.separatorColor.CGColor;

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
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_creatorLabel];

        [NSLayoutConstraint activateConstraints:@[
            [_previewView.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
            [_previewView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
            [_previewView.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
            [_previewView.heightAnchor constraintEqualToAnchor:_previewView.widthAnchor multiplier:16.0 / 9.0],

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
    [self stopAnimatingPreview];
    self.requestedURL = nil;
    self.nameLabel.text = nil;
    self.creatorLabel.text = nil;
}

- (void)stopAnimatingPreview {
    [self.previewTask cancel];
    self.previewTask = nil;
    [self.previewView stopAnimating];
    self.previewView.animationImages = nil;
    self.previewView.image = nil;
}

- (void)configureWithWallpaper:(TMCommunityWallpaper *)wallpaper {
    [self stopAnimatingPreview];
    self.nameLabel.text = wallpaper.name;
    self.creatorLabel.text = [@"by " stringByAppendingString:wallpaper.creator];

    if (!wallpaper.previewURL) return;
    NSString *urlString = wallpaper.previewURL.absoluteString;
    self.requestedURL = urlString;
    __weak typeof(self) weakSelf = self;
    self.previewTask = [[TMImageCache sharedCache] loadPreviewAtURL:wallpaper.previewURL
                                                          progress:^(TMAnimatedImage *partial) {
        TMCommunityCell *cell = weakSelf;
        if (!cell || ![cell.requestedURL isEqualToString:urlString]) return;
        if (cell.previewView.animationImages.count == 0 && partial.poster) {
            cell.previewView.image = partial.poster;
        }
    }
                                                         completion:^(TMAnimatedImage *image) {
        TMCommunityCell *cell = weakSelf;
        if (!cell || ![cell.requestedURL isEqualToString:urlString] || !image) return;
        if (image.frames.count > 0) {
            cell.previewView.image = nil;
            cell.previewView.animationImages = image.frames;
            cell.previewView.animationDuration = image.duration;
            cell.previewView.animationRepeatCount = 0;
            [cell.previewView startAnimating];
        } else {
            cell.previewView.image = image.poster;
        }
    }];
}

@end

@interface TMCommunityViewController () <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UISearchResultsUpdating>
@property (nonatomic, strong) TMCommunityCatalog *catalog;
@property (nonatomic, copy) NSArray<TMCommunityWallpaper *> *allItems;
@property (nonatomic, copy) NSArray<TMCommunityWallpaper *> *visibleItems;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, copy, nullable) NSString *loadError;
@property (nonatomic, assign) BOOL hasLoadedOnce;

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
        _allItems = @[];
        _visibleItems = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Community";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;

    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.minimumInteritemSpacing = 10;
    layout.minimumLineSpacing = 16;
    layout.sectionInset = UIEdgeInsetsMake(12, 14, 24, 14);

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
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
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

    [self updateEmptyState];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.navigationController.navigationBar.prefersLargeTitles = YES;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!self.hasLoadedOnce) {
        self.hasLoadedOnce = YES;
        [self fetchCatalog];
    }
}

#pragma mark - Loading

- (void)fetchCatalog {
    self.loading = YES;
    self.loadError = nil;
    [self updateEmptyState];
    __weak typeof(self) weakSelf = self;
    [self.catalog fetchWithCompletion:^(NSArray<TMCommunityWallpaper *> *items, NSError *error) {
        TMCommunityViewController *self_ = weakSelf;
        if (!self_) return;
        self_.loading = NO;
        [self_.refreshControl endRefreshing];
        if (error) {
            self_.loadError = error.localizedDescription;
        } else {
            self_.allItems = items ?: @[];
            self_.loadError = nil;
        }
        [self_ applyFilter];
        [self_ updateEmptyState];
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
    } else if (self.loadError.length > 0) {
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
        [cell configureWithWallpaper:self.visibleItems[indexPath.item]];
    }
    return cell;
}

- (CGSize)collectionView:(UICollectionView *)collectionView
                    layout:(UICollectionViewLayout *)collectionViewLayout
    sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat available = self.view.bounds.size.width - 14 * 2 - 10;
    CGFloat width = floor(available / 2.0);
    return CGSizeMake(width, floor(width * 16.0 / 9.0) + 46);
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.item >= (NSInteger)self.visibleItems.count) return;
    TMCommunityWallpaper *item = self.visibleItems[indexPath.item];
    TMWallpaperDetailViewController *detail = [[TMWallpaperDetailViewController alloc] initWithWallpaper:item];
    [self.navigationController pushViewController:detail animated:YES];
}

@end

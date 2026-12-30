#import "TMCommunityViewController.h"
#import "TMCommunityCatalog.h"
#import "TMImageCache.h"
#import "TMClient.h"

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
@property (nonatomic, strong) TMClient *client;
@property (nonatomic, copy) NSArray<TMCommunityWallpaper *> *allItems;
@property (nonatomic, copy) NSArray<TMCommunityWallpaper *> *visibleItems;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, copy, nullable) NSString *loadError;
@property (nonatomic, assign) BOOL hasLoadedOnce;

@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UIRefreshControl *refreshControl;
@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UIView *hud;
@property (nonatomic, strong) UILabel *hudLabel;
@property (nonatomic, strong) UIActivityIndicatorView *hudSpinner;
@end

@implementation TMCommunityViewController

- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _catalog = [TMCommunityCatalog sharedCatalog];
        _client = [TMClient sharedClient];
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

    [self buildHud];
    [self updateEmptyState];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (self.hud.superview == nil && self.navigationController.view) {
        [self.navigationController.view addSubview:self.hud];
        [self pinHud];
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!self.hasLoadedOnce) {
        self.hasLoadedOnce = YES;
        [self fetchCatalog];
    }
}

#pragma mark - HUD

- (void)buildHud {
    self.hud = [[UIView alloc] initWithFrame:CGRectZero];
    self.hud.translatesAutoresizingMaskIntoConstraints = NO;
    self.hud.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.84];
    self.hud.layer.cornerRadius = 16;
    self.hud.hidden = YES;

    self.hudSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.hudSpinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.hudSpinner.color = UIColor.whiteColor;
    self.hudSpinner.hidesWhenStopped = NO;

    self.hudLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.hudLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.hudLabel.textColor = UIColor.whiteColor;
    self.hudLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    self.hudLabel.textAlignment = NSTextAlignmentCenter;
    self.hudLabel.numberOfLines = 0;

    [self.hud addSubview:self.hudSpinner];
    [self.hud addSubview:self.hudLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.hud.widthAnchor constraintEqualToConstant:230],
        [self.hudSpinner.topAnchor constraintEqualToAnchor:self.hud.topAnchor constant:20],
        [self.hudSpinner.centerXAnchor constraintEqualToAnchor:self.hud.centerXAnchor],
        [self.hudLabel.topAnchor constraintEqualToAnchor:self.hudSpinner.bottomAnchor constant:10],
        [self.hudLabel.leadingAnchor constraintEqualToAnchor:self.hud.leadingAnchor constant:16],
        [self.hudLabel.trailingAnchor constraintEqualToAnchor:self.hud.trailingAnchor constant:-16],
        [self.hudLabel.bottomAnchor constraintEqualToAnchor:self.hud.bottomAnchor constant:-18]
    ]];
}

- (void)pinHud {
    UIView *host = self.hud.superview;
    if (!host) return;
    [NSLayoutConstraint activateConstraints:@[
        [self.hud.centerXAnchor constraintEqualToAnchor:host.centerXAnchor],
        [self.hud.centerYAnchor constraintEqualToAnchor:host.centerYAnchor]
    ]];
}

- (void)setBusy:(BOOL)busy text:(nullable NSString *)text {
    self.busy = busy;
    if (busy) {
        if (self.hud.superview == nil && self.navigationController.view) {
            [self.navigationController.view addSubview:self.hud];
            [self pinHud];
        }
        self.hudLabel.text = text.length ? text : @"Working…";
        [self.hudSpinner startAnimating];
        self.hud.hidden = NO;
        self.collectionView.userInteractionEnabled = NO;
    } else {
        [self.hudSpinner stopAnimating];
        self.hud.hidden = YES;
        self.collectionView.userInteractionEnabled = YES;
    }
    self.navigationItem.rightBarButtonItem.enabled = !busy;
}

#pragma mark - Loading

- (void)fetchCatalog {
    if (self.busy) {
        [self.refreshControl endRefreshing];
        return;
    }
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
    if (self.busy || indexPath.item >= (NSInteger)self.visibleItems.count) return;
    TMCommunityWallpaper *item = self.visibleItems[indexPath.item];
    NSString *message = [NSString stringWithFormat:@"by %@\n\n%@\n\nInstall this wallpaper to PosterBoard?",
                         item.creator, item.summary.length ? item.summary : @"No description."];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:item.name
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Install" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf installWallpaper:item];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Install

- (void)installWallpaper:(TMCommunityWallpaper *)item {
    if (self.busy) return;
    NSString *safeID = item.wallpaperID.length ? item.wallpaperID : NSUUID.UUID.UUIDString;
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"] invertedSet];
    safeID = [[safeID componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@""];
    if (safeID.length == 0) safeID = NSUUID.UUID.UUIDString;

    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"cap-%@.tendies", safeID]];
    NSURL *tmpURL = [NSURL fileURLWithPath:tmpPath];

    [self setBusy:YES text:@"Downloading wallpaper…"];
    __weak typeof(self) weakSelf = self;
    [self.catalog downloadWallpaper:item to:tmpURL completion:^(NSError *error) {
        TMCommunityViewController *self_ = weakSelf;
        if (!self_) return;
        if (error) {
            [self_ setBusy:NO text:nil];
            [self_ showAlertWithTitle:@"Download Failed" message:error.localizedDescription];
            return;
        }
        self_.hudLabel.text = @"Installing wallpaper…";
        [self_.client sendRequestAsync:@{ @"op": @"install", @"path": tmpPath, @"name": item.name }
                            completion:^(NSDictionary *resp, NSError *clientError) {
            TMCommunityViewController *s = weakSelf;
            if (!s) return;
            [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
            [s setBusy:NO text:nil];
            if (clientError) {
                [s showAlertWithTitle:@"Install Failed" message:clientError.localizedDescription];
                return;
            }
            if (![resp[@"ok"] boolValue]) {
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
            [[NSNotificationCenter defaultCenter] postNotificationName:TMInstalledWallpapersDidChangeNotification object:nil];
            [s showAlertWithTitle:@"Installed" message:message];
        }];
    }];
}

- (void)showAlertWithTitle:(NSString *)title message:(nullable NSString *)message {
    void (^present)(void) = ^{
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    };
    if ([NSThread isMainThread]) present();
    else dispatch_async(dispatch_get_main_queue(), present);
}

@end

#import "TMWallpapersViewController.h"
#import "TMClient.h"
#import "TMCollectionsRefresh.h"
#import "TMTheme.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <sys/utsname.h>

static UIImage *TMInstalledTileImage(void) {
    static UIImage *image = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        image = [TMTheme iconTileWithSymbol:@"sparkles"
                                       size:52.0
                                     colors:[TMTheme accentGradientColors]
                               cornerRadius:15.0];
    });
    return image;
}

static UIImage *TMOtherTileImage(void) {
    static UIImage *image = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIColor *top = [UIColor colorWithWhite:0.56 alpha:1.0];
        UIColor *bottom = [UIColor colorWithWhite:0.40 alpha:1.0];
        image = [TMTheme iconTileWithSymbol:@"square.stack.3d.up"
                                       size:52.0
                                     colors:@[ top, bottom ]
                               cornerRadius:15.0];
    });
    return image;
}

#pragma mark - Cell

@interface TMWallpaperCell : UITableViewCell
@property (nonatomic, strong) UIImageView *tileView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UIStackView *rowStack;
@property (nonatomic, strong, nullable) UILabel *badgeLabel;
- (void)configureWithItem:(NSDictionary *)item managed:(BOOL)managed subtitle:(NSString *)subtitle;
@end

@implementation TMWallpaperCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.backgroundColor = [TMTheme cardColor];

        _tileView = [[UIImageView alloc] init];
        _tileView.translatesAutoresizingMaskIntoConstraints = NO;
        _tileView.contentMode = UIViewContentModeCenter;
        [_tileView.widthAnchor constraintEqualToConstant:52.0].active = YES;
        [_tileView.heightAnchor constraintEqualToConstant:52.0].active = YES;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [TMTheme roundedFontOfSize:16 weight:UIFontWeightSemibold];
        _nameLabel.textColor = UIColor.labelColor;
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _nameLabel.numberOfLines = 1;

        _detailLabel = [[UILabel alloc] init];
        _detailLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        _detailLabel.textColor = UIColor.secondaryLabelColor;
        _detailLabel.numberOfLines = 2;

        UIStackView *textStack = [[UIStackView alloc] initWithArrangedSubviews:@[ _nameLabel, _detailLabel ]];
        textStack.axis = UILayoutConstraintAxisVertical;
        textStack.alignment = UIStackViewAlignmentFill;
        textStack.spacing = 2.0;
        [textStack setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

        _rowStack = [[UIStackView alloc] initWithArrangedSubviews:@[ _tileView, textStack ]];
        _rowStack.translatesAutoresizingMaskIntoConstraints = NO;
        _rowStack.axis = UILayoutConstraintAxisHorizontal;
        _rowStack.alignment = UIStackViewAlignmentCenter;
        _rowStack.spacing = 12.0;
        [self.contentView addSubview:_rowStack];

        [NSLayoutConstraint activateConstraints:@[
            [_rowStack.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14.0],
            [_rowStack.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14.0],
            [_rowStack.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10.0],
            [_rowStack.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10.0]
        ]];
    }
    return self;
}

- (void)configureWithItem:(NSDictionary *)item managed:(BOOL)managed subtitle:(NSString *)subtitle {
    self.tileView.image = managed ? TMInstalledTileImage() : TMOtherTileImage();
    NSString *name = [item[@"name"] isKindOfClass:NSString.class] ? item[@"name"] : @"Wallpaper";
    self.nameLabel.text = name;
    self.detailLabel.text = subtitle;
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.accessoryType = UITableViewCellAccessoryNone;

    if (self.badgeLabel) {
        [self.rowStack removeArrangedSubview:self.badgeLabel];
        [self.badgeLabel removeFromSuperview];
        self.badgeLabel = nil;
    }
    NSString *badgeText = nil;
    NSString *badgeSymbol = nil;
    UIColor *badgeColor = nil;
    if (managed) {
        NSNumber *rebuiltAt = [item[@"rebuiltAt"] isKindOfClass:NSNumber.class] ? item[@"rebuiltAt"] : nil;
        if (rebuiltAt.doubleValue > 0) {
            badgeText = @"Rebuilt";
            badgeSymbol = @"arrow.triangle.2.circlepath";
            badgeColor = [TMTheme accentColor];
        }
    } else {
        badgeText = @"Other";
        badgeColor = UIColor.secondaryLabelColor;
    }
    if (badgeText.length == 0) return;
    UILabel *badge = [TMTheme pillLabelWithText:badgeText
                                         symbol:badgeSymbol
                                      textColor:badgeColor
                                backgroundColor:[TMTheme mutedFillColor]];
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    [badge setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [badge setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [self.rowStack addArrangedSubview:badge];
    self.badgeLabel = badge;
}

@end

#pragma mark - Controller

@interface TMWallpapersViewController () <UIDocumentPickerDelegate>

@property (nonatomic, strong) TMClient *client;
@property (nonatomic, copy) NSArray<NSDictionary *> *managedItems;
@property (nonatomic, copy) NSArray<NSDictionary *> *unmanagedItems;
@property (nonatomic, assign) BOOL showUnmanaged;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, assign) BOOL refreshing;
@property (nonatomic, assign) NSUInteger listGeneration;
@property (nonatomic, copy, nullable) NSString *daemonError;

@property (nonatomic, strong) UIBarButtonItem *addButton;
@property (nonatomic, strong) UIBarButtonItem *menuButton;
@property (nonatomic, strong) UIView *headerView;
@property (nonatomic, strong) UIImageView *daemonDot;
@property (nonatomic, strong) UILabel *daemonLabel;
@property (nonatomic, strong) UILabel *installedCountLabel;
@property (nonatomic, strong) UILabel *otherCountLabel;
@property (nonatomic, strong) TMGradientButton *importButton;
@property (nonatomic, strong) UIButton *refreshButton;
@property (nonatomic, strong) UIView *hud;
@property (nonatomic, strong) UILabel *hudLabel;
@property (nonatomic, strong) UIActivityIndicatorView *hudSpinner;

- (NSString *)deviceModelIdentifier;
- (nullable NSString *)logicalScreenClass;

@end

@implementation TMWallpapersViewController

#pragma mark - Lifecycle

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _client = [TMClient sharedClient];
        _managedItems = @[];
        _unmanagedItems = @[];
        _loading = YES;
        _showUnmanaged = [[NSUserDefaults standardUserDefaults] boolForKey:@"showUnmanaged"];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Tendies";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;

    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 76.0;
    self.tableView.sectionHeaderTopPadding = 8.0;
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 80, 0, 0);
    self.tableView.showsVerticalScrollIndicator = YES;

    UIBarButtonItem *addItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"plus.circle.fill"]
                                                                style:UIBarButtonItemStylePlain
                                                               target:self
                                                               action:@selector(didTapAdd)];
    addItem.accessibilityLabel = @"Import .tendies";
    self.addButton = addItem;

    UIBarButtonItem *menuItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                                                                 menu:[self buildMenu]];
    menuItem.accessibilityLabel = @"More actions";
    self.menuButton = menuItem;
    self.navigationItem.rightBarButtonItems = @[ self.addButton, self.menuButton ];

    self.refreshControl = [[UIRefreshControl alloc] init];
    self.refreshControl.tintColor = [TMTheme accentColor];
    [self.refreshControl addTarget:self action:@selector(handleRefresh) forControlEvents:UIControlEventValueChanged];
    self.tableView.refreshControl = self.refreshControl;

    [self installStatusHeader];
    [self buildHud];
    [self updateViewState];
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
    if (!self.busy) {
        [self reloadList];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self sizeTableHeaderToFit];
}

#pragma mark - Menu

- (UIMenu *)buildMenu {
    __weak typeof(self) weakSelf = self;
    BOOL hasManaged = self.managedItems.count > 0;

    UIAction *refresh = [UIAction actionWithTitle:@"Refresh"
                                            image:[UIImage systemImageNamed:@"arrow.clockwise"]
                                       identifier:nil
                                          handler:^(UIAction *a) { [weakSelf reloadList]; }];

    UIAction *toggle = [UIAction actionWithTitle:@"Show Other Descriptors"
                                           image:[UIImage systemImageNamed:self.showUnmanaged ? @"eye.slash" : @"eye"]
                                      identifier:nil
                                         handler:^(UIAction *a) {
        TMWallpapersViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.showUnmanaged = !strongSelf.showUnmanaged;
        [[NSUserDefaults standardUserDefaults] setBool:strongSelf.showUnmanaged forKey:@"showUnmanaged"];
        [strongSelf.tableView reloadData];
        [strongSelf updateViewState];
    }];
    toggle.state = self.showUnmanaged ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *removeAll = [UIAction actionWithTitle:@"Remove All Installed…"
                                              image:[UIImage systemImageNamed:@"trash"]
                                         identifier:nil
                                            handler:^(UIAction *a) { [weakSelf confirmRemoveAllManaged]; }];
    removeAll.attributes = UIMenuElementAttributesDestructive;
    if (!hasManaged) removeAll.attributes |= UIMenuElementAttributesDisabled;

    UIAction *refreshCollections = [UIAction actionWithTitle:@"Refresh Collections"
                                                       image:[UIImage systemImageNamed:@"arrow.triangle.2.circlepath"]
                                                  identifier:nil
                                                     handler:^(UIAction *a) { [weakSelf performCollectionsRefresh]; }];

    UIAction *respring = [UIAction actionWithTitle:@"Respring"
                                             image:[UIImage systemImageNamed:@"arrow.counterclockwise"]
                                        identifier:nil
                                           handler:^(UIAction *a) { [weakSelf confirmRespring]; }];

    return [UIMenu menuWithTitle:@""
                        children:@[ refresh, toggle, removeAll, refreshCollections, respring ]];
}

- (void)rebuildMenu {
    self.menuButton.menu = [self buildMenu];
}

#pragma mark - Data loading

- (void)handleRefresh {
    if (self.busy) {
        [self.refreshControl endRefreshing];
        return;
    }
    [self reloadList];
}

- (void)reloadList {
    if (self.busy) {
        [self.refreshControl endRefreshing];
        return;
    }
    self.refreshing = YES;
    NSUInteger generation = ++self.listGeneration;
    __weak typeof(self) weakSelf = self;
    NSMutableDictionary *listRequest = [@{ @"op": @"list", @"sizes": @NO } mutableCopy];
    NSString *listScreenClass = [self logicalScreenClass];
    if (listScreenClass.length) listRequest[@"screenClass"] = listScreenClass;
    NSString *listDeviceModel = [self deviceModelIdentifier];
    if (listDeviceModel.length) listRequest[@"deviceModel"] = listDeviceModel;
    [self.client sendRequestAsync:listRequest completion:^(NSDictionary *resp, NSError *err) {
        TMWallpapersViewController *self_ = weakSelf;
        if (!self_) return;
        if (generation != self_.listGeneration) return;
        self_.refreshing = NO;
        self_.loading = NO;
        [self_.refreshControl endRefreshing];
        if (err) {
            self_.daemonError = err.localizedDescription;
            self_.managedItems = @[];
            self_.unmanagedItems = @[];
        } else if (![resp[@"ok"] boolValue]) {
            self_.daemonError = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"tendiesd returned an error.";
            self_.managedItems = @[];
            self_.unmanagedItems = @[];
        } else {
            self_.daemonError = nil;
            self_.managedItems = [resp[@"items"] isKindOfClass:NSArray.class] ? resp[@"items"] : @[];
            self_.unmanagedItems = [resp[@"unmanaged"] isKindOfClass:NSArray.class] ? resp[@"unmanaged"] : @[];
        }
        [self_.tableView reloadData];
        [self_ updateViewState];
    }];
}

#pragma mark - Header

- (void)installStatusHeader {
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 200.0)];
    header.backgroundColor = UIColor.clearColor;

    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [TMTheme cardColor];
    card.layer.cornerRadius = 24.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.borderWidth = 0.5;
    card.layer.borderColor = [TMTheme cardStrokeColor].CGColor;
    [header addSubview:card];

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.image = [TMTheme iconTileWithSymbol:@"sparkles"
                                            size:46.0
                                          colors:[TMTheme accentGradientColors]
                                    cornerRadius:14.0];
    [iconView.widthAnchor constraintEqualToConstant:46.0].active = YES;
    [iconView.heightAnchor constraintEqualToConstant:46.0].active = YES;

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = @"Wallpaper Library";
    titleLabel.font = [TMTheme roundedFontOfSize:18 weight:UIFontWeightBold];
    titleLabel.textColor = UIColor.labelColor;

    self.daemonDot = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"circle.fill"]];
    self.daemonDot.translatesAutoresizingMaskIntoConstraints = NO;
    self.daemonDot.contentMode = UIViewContentModeScaleAspectFit;
    self.daemonDot.tintColor = [TMTheme successColor];
    [self.daemonDot.widthAnchor constraintEqualToConstant:8.0].active = YES;
    [self.daemonDot.heightAnchor constraintEqualToConstant:8.0].active = YES;

    self.daemonLabel = [[UILabel alloc] init];
    self.daemonLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    self.daemonLabel.textColor = UIColor.secondaryLabelColor;
    self.daemonLabel.text = @"Checking tendiesd…";
    self.daemonLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    UIStackView *statusRow = [[UIStackView alloc] initWithArrangedSubviews:@[ self.daemonDot, self.daemonLabel ]];
    statusRow.axis = UILayoutConstraintAxisHorizontal;
    statusRow.alignment = UIStackViewAlignmentCenter;
    statusRow.spacing = 5.0;

    UIStackView *titleStack = [[UIStackView alloc] initWithArrangedSubviews:@[ titleLabel, statusRow ]];
    titleStack.axis = UILayoutConstraintAxisVertical;
    titleStack.alignment = UIStackViewAlignmentLeading;
    titleStack.spacing = 2.0;

    UIStackView *topRow = [[UIStackView alloc] initWithArrangedSubviews:@[ iconView, titleStack ]];
    topRow.axis = UILayoutConstraintAxisHorizontal;
    topRow.alignment = UIStackViewAlignmentCenter;
    topRow.spacing = 12.0;

    self.installedCountLabel = [self statValueLabel];
    self.otherCountLabel = [self statValueLabel];
    UIView *installedStat = [self statTileWithValue:self.installedCountLabel caption:@"Installed"];
    UIView *otherStat = [self statTileWithValue:self.otherCountLabel caption:@"Other descriptors"];
    UIStackView *statsRow = [[UIStackView alloc] initWithArrangedSubviews:@[ installedStat, otherStat ]];
    statsRow.axis = UILayoutConstraintAxisHorizontal;
    statsRow.distribution = UIStackViewDistributionFillEqually;
    statsRow.alignment = UIStackViewAlignmentFill;
    statsRow.spacing = 10.0;

    self.importButton = [[TMGradientButton alloc] initWithTitle:@"Import" symbol:@"plus"];
    self.importButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.importButton.cornerRadius = 14.0;
    self.importButton.accessibilityLabel = @"Import .tendies";
    [self.importButton addTarget:self action:@selector(didTapAdd) forControlEvents:UIControlEventTouchUpInside];
    [self.importButton.heightAnchor constraintEqualToConstant:44.0].active = YES;

    UIButtonConfiguration *refreshConfig = [UIButtonConfiguration grayButtonConfiguration];
    refreshConfig.title = @"Refresh";
    refreshConfig.image = [UIImage systemImageNamed:@"arrow.triangle.2.circlepath"
                              withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:14.0 weight:UIImageSymbolWeightSemibold]];
    refreshConfig.imagePadding = 6.0;
    refreshConfig.imagePlacement = NSDirectionalRectEdgeLeading;
    refreshConfig.cornerStyle = UIButtonConfigurationCornerStyleFixed;
    refreshConfig.background.cornerRadius = 14.0;
    refreshConfig.baseForegroundColor = UIColor.labelColor;
    refreshConfig.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary<NSAttributedStringKey, id> *out = [incoming mutableCopy];
        out[NSFontAttributeName] = [TMTheme roundedFontOfSize:15 weight:UIFontWeightSemibold];
        return out;
    };
    self.refreshButton = [UIButton buttonWithConfiguration:refreshConfig primaryAction:nil];
    self.refreshButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.refreshButton.accessibilityLabel = @"Refresh Collections";
    [self.refreshButton addTarget:self action:@selector(performCollectionsRefresh) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *buttonsRow = [[UIStackView alloc] initWithArrangedSubviews:@[ self.importButton, self.refreshButton ]];
    buttonsRow.axis = UILayoutConstraintAxisHorizontal;
    buttonsRow.distribution = UIStackViewDistributionFillEqually;
    buttonsRow.alignment = UIStackViewAlignmentFill;
    buttonsRow.spacing = 10.0;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[ topRow, statsRow, buttonsRow ]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentFill;
    stack.spacing = 14.0;
    [card addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:header.topAnchor constant:6.0],
        [card.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16.0],
        [card.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-16.0],
        [card.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-10.0],
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:16.0],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16.0]
    ]];

    self.headerView = header;
    self.tableView.tableHeaderView = header;
    [self sizeTableHeaderToFit];
}

- (UILabel *)statValueLabel {
    UILabel *label = [[UILabel alloc] init];
    label.font = [TMTheme roundedFontOfSize:24 weight:UIFontWeightBold];
    label.textColor = UIColor.labelColor;
    label.text = @"0";
    return label;
}

- (UIView *)statTileWithValue:(UILabel *)valueLabel caption:(NSString *)caption {
    UIView *tile = [[UIView alloc] init];
    tile.translatesAutoresizingMaskIntoConstraints = NO;
    tile.backgroundColor = [TMTheme mutedFillColor];
    tile.layer.cornerRadius = 16.0;
    tile.layer.cornerCurve = kCACornerCurveContinuous;

    UILabel *captionLabel = [[UILabel alloc] init];
    captionLabel.text = caption;
    captionLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    captionLabel.textColor = UIColor.secondaryLabelColor;
    captionLabel.numberOfLines = 1;
    captionLabel.adjustsFontSizeToFitWidth = YES;
    captionLabel.minimumScaleFactor = 0.8;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[ valueLabel, captionLabel ]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentLeading;
    stack.spacing = 1.0;
    [tile addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:tile.topAnchor constant:10.0],
        [stack.leadingAnchor constraintEqualToAnchor:tile.leadingAnchor constant:12.0],
        [stack.trailingAnchor constraintEqualToAnchor:tile.trailingAnchor constant:-12.0],
        [stack.bottomAnchor constraintEqualToAnchor:tile.bottomAnchor constant:-10.0]
    ]];
    return tile;
}

- (void)sizeTableHeaderToFit {
    UIView *header = self.tableView.tableHeaderView;
    if (!header) return;
    CGFloat width = self.tableView.bounds.size.width;
    if (width <= 0) return;
    CGSize target = CGSizeMake(width, UILayoutFittingCompressedSize.height);
    CGSize size = [header systemLayoutSizeFittingSize:target
                        withHorizontalFittingPriority:UILayoutPriorityRequired
                              verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGFloat height = ceil(size.height);
    if (fabs(height - header.frame.size.height) > 0.5 || fabs(width - header.frame.size.width) > 0.5) {
        header.frame = CGRectMake(0, 0, width, height);
        self.tableView.tableHeaderView = header;
    }
}

#pragma mark - State + empties

- (void)setTableHeaderVisible:(BOOL)visible {
    if (visible) {
        if (self.tableView.tableHeaderView != self.headerView) {
            self.tableView.tableHeaderView = self.headerView;
            [self sizeTableHeaderToFit];
        }
    } else if (self.tableView.tableHeaderView != nil) {
        self.tableView.tableHeaderView = nil;
    }
}

- (void)applyLocalRemovalForKeys:(NSArray<NSString *> *)keys {
    if (keys.count == 0) return;
    NSSet<NSString *> *removedKeys = [NSSet setWithArray:keys];
    BOOL changed = NO;

    NSMutableArray<NSDictionary *> *managed = [NSMutableArray array];
    for (NSDictionary *item in self.managedItems) {
        NSString *key = [item[@"key"] isKindOfClass:NSString.class] ? item[@"key"] : nil;
        if (key && [removedKeys containsObject:key]) changed = YES;
        else [managed addObject:item];
    }
    NSMutableArray<NSDictionary *> *unmanaged = [NSMutableArray array];
    for (NSDictionary *item in self.unmanagedItems) {
        NSString *key = [item[@"key"] isKindOfClass:NSString.class] ? item[@"key"] : nil;
        if (key && [removedKeys containsObject:key]) changed = YES;
        else [unmanaged addObject:item];
    }
    if (changed) {
        self.managedItems = managed;
        self.unmanagedItems = unmanaged;
        [self.tableView reloadData];
        [self updateViewState];
    }
}

- (void)updateViewState {
    BOOL hasManaged = self.managedItems.count > 0;
    BOOL hasUnmanaged = self.showUnmanaged && self.unmanagedItems.count > 0;
    BOOL showsEmptyState = NO;

    if (self.daemonError) {
        self.tableView.backgroundView = [self emptyStateViewWithTitle:@"Can't Load Wallpapers"
                                                              message:self.daemonError
                                                              spinner:NO
                                                                retry:YES];
        showsEmptyState = YES;
    } else if (self.loading && !hasManaged && !hasUnmanaged) {
        self.tableView.backgroundView = [self emptyStateViewWithTitle:@"Loading…"
                                                              message:nil
                                                              spinner:YES
                                                                retry:NO];
        showsEmptyState = YES;
    } else if (!hasManaged && !hasUnmanaged) {
        NSString *message = self.showUnmanaged
            ? @"PosterBoard has no descriptors yet. Import a .tendies wallpaper pack to get started."
            : @"Import a .tendies wallpaper pack to get started.";
        self.tableView.backgroundView = [self emptyStateViewWithTitle:@"No Wallpapers Yet"
                                                              message:message
                                                              spinner:NO
                                                                retry:NO];
        showsEmptyState = YES;
    } else {
        self.tableView.backgroundView = nil;
    }
    // The empty-state background is centred over the full table; hide the
    // library card while it is showing so the two never overlap.
    [self setTableHeaderVisible:!showsEmptyState];
    self.tableView.separatorStyle = showsEmptyState
        ? UITableViewCellSeparatorStyleNone
        : UITableViewCellSeparatorStyleSingleLine;

    self.installedCountLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)self.managedItems.count];
    self.otherCountLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)self.unmanagedItems.count];

    if (self.daemonError) {
        self.daemonDot.tintColor = UIColor.systemRedColor;
        self.daemonLabel.text = @"tendiesd unavailable";
    } else {
        self.daemonDot.tintColor = [TMTheme successColor];
        self.daemonLabel.text = @"tendiesd connected";
    }

    self.tableView.userInteractionEnabled = !self.busy;
    self.addButton.enabled = !self.busy;
    self.menuButton.enabled = !self.busy;
    self.refreshControl.enabled = !self.busy;
    self.importButton.enabled = !self.busy;
    self.refreshButton.enabled = !self.busy;
    self.importButton.alpha = self.busy ? 0.8 : 1.0;
    self.refreshButton.alpha = self.busy ? 0.8 : 1.0;

    [self rebuildMenu];
    if (self.busy) [self.refreshControl endRefreshing];
}

- (UIView *)emptyStateViewWithTitle:(NSString *)title
                            message:(nullable NSString *)message
                            spinner:(BOOL)spinner
                              retry:(BOOL)retry {
    UIView *container = [[UIView alloc] initWithFrame:self.tableView.bounds];
    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 12.0;
    [container addSubview:stack];

    if (spinner) {
        UIActivityIndicatorView *spinnerView = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
        spinnerView.color = [TMTheme accentColor];
        [spinnerView startAnimating];
        [stack addArrangedSubview:spinnerView];
    } else {
        UIImageView *iconView = [[UIImageView alloc] init];
        iconView.translatesAutoresizingMaskIntoConstraints = NO;
        iconView.image = [TMTheme iconTileWithSymbol:retry ? @"exclamationmark.triangle.fill" : @"photo.on.rectangle.angled"
                                                size:72.0
                                              colors:retry
                ? @[ UIColor.systemOrangeColor, UIColor.systemRedColor ]
                : [TMTheme accentGradientColors]
                                        cornerRadius:22.0];
        [iconView.widthAnchor constraintEqualToConstant:72.0].active = YES;
        [iconView.heightAnchor constraintEqualToConstant:72.0].active = YES;
        [stack addArrangedSubview:iconView];
        [stack setCustomSpacing:6.0 afterView:iconView];
    }

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = title;
    titleLabel.font = [TMTheme roundedFontOfSize:22 weight:UIFontWeightBold];
    titleLabel.textColor = UIColor.labelColor;
    titleLabel.textAlignment = NSTextAlignmentCenter;
    titleLabel.numberOfLines = 0;
    [stack addArrangedSubview:titleLabel];

    if (message.length > 0) {
        UILabel *messageLabel = [[UILabel alloc] init];
        messageLabel.text = message;
        messageLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        messageLabel.textColor = UIColor.secondaryLabelColor;
        messageLabel.textAlignment = NSTextAlignmentCenter;
        messageLabel.numberOfLines = 0;
        [stack addArrangedSubview:messageLabel];
    }

    if (retry) {
        TMGradientButton *retryButton = [[TMGradientButton alloc] initWithTitle:@"Retry" symbol:@"arrow.clockwise"];
        retryButton.translatesAutoresizingMaskIntoConstraints = NO;
        retryButton.cornerRadius = 14.0;
        [retryButton addTarget:self action:@selector(reloadList) forControlEvents:UIControlEventTouchUpInside];
        [retryButton.widthAnchor constraintEqualToConstant:150.0].active = YES;
        [retryButton.heightAnchor constraintEqualToConstant:44.0].active = YES;
        [stack addArrangedSubview:retryButton];
        [stack setCustomSpacing:16.0 afterView:retryButton];
    } else if (!spinner) {
        TMGradientButton *importButton = [[TMGradientButton alloc] initWithTitle:@"Import .tendies" symbol:@"plus"];
        importButton.translatesAutoresizingMaskIntoConstraints = NO;
        importButton.cornerRadius = 14.0;
        [importButton addTarget:self action:@selector(didTapAdd) forControlEvents:UIControlEventTouchUpInside];
        [importButton.widthAnchor constraintEqualToConstant:190.0].active = YES;
        [importButton.heightAnchor constraintEqualToConstant:46.0].active = YES;
        [stack addArrangedSubview:importButton];
        [stack setCustomSpacing:16.0 afterView:importButton];
    }

    [NSLayoutConstraint activateConstraints:@[
        [stack.centerYAnchor constraintEqualToAnchor:container.centerYAnchor constant:-40.0],
        [stack.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:28.0],
        [stack.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-28.0]
    ]];
    return container;
}

#pragma mark - HUD

- (void)buildHud {
    UIVisualEffectView *hud = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    hud.translatesAutoresizingMaskIntoConstraints = NO;
    hud.layer.cornerRadius = 22.0;
    hud.layer.cornerCurve = kCACornerCurveContinuous;
    hud.clipsToBounds = YES;
    hud.hidden = YES;
    self.hud = hud;

    self.hudSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.hudSpinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.hudSpinner.color = UIColor.whiteColor;
    self.hudSpinner.hidesWhenStopped = NO;

    self.hudLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.hudLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.hudLabel.textColor = UIColor.whiteColor;
    self.hudLabel.font = [TMTheme roundedFontOfSize:15 weight:UIFontWeightSemibold];
    self.hudLabel.textAlignment = NSTextAlignmentCenter;
    self.hudLabel.numberOfLines = 0;

    [hud.contentView addSubview:self.hudSpinner];
    [hud.contentView addSubview:self.hudLabel];
    [NSLayoutConstraint activateConstraints:@[
        [hud.widthAnchor constraintEqualToConstant:220.0],
        [self.hudSpinner.topAnchor constraintEqualToAnchor:hud.contentView.topAnchor constant:22.0],
        [self.hudSpinner.centerXAnchor constraintEqualToAnchor:hud.contentView.centerXAnchor],
        [self.hudLabel.topAnchor constraintEqualToAnchor:self.hudSpinner.bottomAnchor constant:10.0],
        [self.hudLabel.leadingAnchor constraintEqualToAnchor:hud.contentView.leadingAnchor constant:16.0],
        [self.hudLabel.trailingAnchor constraintEqualToAnchor:hud.contentView.trailingAnchor constant:-16.0],
        [self.hudLabel.bottomAnchor constraintEqualToAnchor:hud.contentView.bottomAnchor constant:-18.0]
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
        [self.view endEditing:YES];
    } else {
        [self.hudSpinner stopAnimating];
        self.hud.hidden = YES;
    }
    [self updateViewState];
}

#pragma mark - Table

- (NSDictionary *)itemAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        return indexPath.row < (NSInteger)self.managedItems.count ? self.managedItems[indexPath.row] : nil;
    }
    return indexPath.row < (NSInteger)self.unmanagedItems.count ? self.unmanagedItems[indexPath.row] : nil;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.showUnmanaged ? 2 : 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return self.managedItems.count;
    return self.showUnmanaged ? self.unmanagedItems.count : 0;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) {
        return self.managedItems.count > 0 ? @"Installed by Tendies" : nil;
    }
    return (self.showUnmanaged && self.unmanagedItems.count > 0) ? @"Other PosterBoard Descriptors" : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        if (self.managedItems.count == 0) return nil;
        return @"Swipe left to rebuild, restore a rebuild, or remove an item. Respring after changes to refresh the wallpaper picker.";
    }
    if (!self.showUnmanaged || self.unmanagedItems.count == 0) return nil;
    return @"These descriptors were not installed by Tendies. Swipe left to delete one directly from PosterBoard.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *identifier = @"WallpaperCell";
    TMWallpaperCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[TMWallpaperCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:identifier];
    }
    NSDictionary *item = [self itemAtIndexPath:indexPath];
    if (!item) return cell;

    BOOL managed = [item[@"managed"] boolValue];
    NSString *name = [item[@"name"] isKindOfClass:NSString.class] ? item[@"name"] : @"Wallpaper";
    [cell configureWithItem:item
                    managed:managed
                   subtitle:[self subtitleForItem:item]];
    if (!managed) {
        cell.nameLabel.text = [self shortenedFolderName:name];
    }
    return cell;
}

- (NSString *)shortenedFolderName:(NSString *)name {
    if (name.length <= 14) return name;
    return [NSString stringWithFormat:@"%@…%@", [name substringToIndex:8], [name substringFromIndex:name.length - 4]];
}

- (NSString *)subtitleForItem:(NSDictionary *)item {
    NSString *label = [item[@"label"] isKindOfClass:NSString.class] ? item[@"label"] : @"Descriptor";
    NSNumber *count = [item[@"descriptorCount"] isKindOfClass:NSNumber.class] ? item[@"descriptorCount"] : @1;
    NSTimeInterval stamp = [item[@"installedAt"] isKindOfClass:NSNumber.class] ? [item[@"installedAt"] doubleValue] : 0;
    NSString *dateText = @"";
    if (stamp > 0) {
        NSDate *date = [NSDate dateWithTimeIntervalSince1970:stamp];
        dateText = [NSDateFormatter localizedStringFromDate:date
                                                 dateStyle:NSDateFormatterMediumStyle
                                                 timeStyle:NSDateFormatterShortStyle];
    }
    if ([item[@"managed"] boolValue]) {
        return [NSString stringWithFormat:@"%@ · %@ descriptor%@%@",
                label, count, count.integerValue == 1 ? @"" : @"s",
                dateText.length ? [@" · " stringByAppendingString:dateText] : @""];
    }
    return [NSString stringWithFormat:@"%@ · not installed by Tendies%@",
            label, dateText.length ? [@" · " stringByAppendingString:dateText] : @""];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.busy) return nil;
    NSDictionary *item = [self itemAtIndexPath:indexPath];
    if (!item) return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                         title:@"Remove"
                                                                       handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        completionHandler(YES);
        [weakSelf confirmRemoveItem:item];
    }];
    remove.image = [UIImage systemImageNamed:@"trash"];
    remove.backgroundColor = UIColor.systemRedColor;
    if (![item[@"managed"] boolValue]) {
        UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:@[ remove ]];
        config.performsFirstActionWithFullSwipe = NO;
        return config;
    }
    UIContextualAction *rebuild = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                         title:@"Rebuild"
                                                                       handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        completionHandler(YES);
        [weakSelf confirmRebuildItem:item];
    }];
    rebuild.image = [UIImage systemImageNamed:@"arrow.triangle.2.circlepath"];
    rebuild.backgroundColor = UIColor.systemBlueColor;
    NSMutableArray<UIContextualAction *> *actions = [NSMutableArray arrayWithObjects:remove, rebuild, nil];
    if ([item[@"canRestore"] boolValue]) {
        UIContextualAction *restore = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                             title:@"Restore"
                                                                           handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
            completionHandler(YES);
            [weakSelf confirmRestoreItem:item];
        }];
        restore.image = [UIImage systemImageNamed:@"arrow.uturn.backward"];
        restore.backgroundColor = UIColor.systemOrangeColor;
        [actions addObject:restore];
    }
    UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:actions];
    config.performsFirstActionWithFullSwipe = NO;
    return config;
}

#pragma mark - Import

- (void)didTapAdd {
    if (self.busy) return;
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];
    UTType *tendiesType = [UTType typeWithFilenameExtension:@"tendies"];
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    if (tendiesType) [types addObject:tendiesType];
    [types addObject:UTTypeZIP];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types
                                                                                                         asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (url) [self importFileAtURL:url];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    // Nothing to do.
}

- (void)importFileAtURL:(NSURL *)url {
    if (self.busy) return;
    if (!url || !url.isFileURL) return;
    [self loadViewIfNeeded];

    NSString *fileName = url.lastPathComponent.length ? url.lastPathComponent : @"wallpaper.tendies";
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"%@-%@", NSUUID.UUID.UUIDString, fileName]];

    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSError *copyError = nil;
    BOOL copied = [[NSFileManager defaultManager] copyItemAtPath:url.path toPath:tmpPath error:&copyError];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!copied) {
        [self showAlertWithTitle:@"Import Failed" message:copyError.localizedDescription ?: @"The file could not be copied."];
        return;
    }

    NSString *displayName = fileName.stringByDeletingPathExtension;
    [self setBusy:YES text:@"Installing wallpaper…"];
    __weak typeof(self) weakSelf = self;
    NSMutableDictionary *installRequest = [@{ @"op": @"install", @"path": tmpPath, @"name": displayName } mutableCopy];
    NSString *screenClass = [self logicalScreenClass];
    if (screenClass.length) installRequest[@"screenClass"] = screenClass;
    NSString *deviceModel = [self deviceModelIdentifier];
    if (deviceModel.length) installRequest[@"deviceModel"] = deviceModel;
    [self.client sendRequestAsync:installRequest
                       completion:^(NSDictionary *resp, NSError *err) {
        TMWallpapersViewController *self_ = weakSelf;
        if (!self_) return;
        [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
        [self_ setBusy:NO text:nil];
        if (err) {
            [self_ showAlertWithTitle:@"Install Failed" message:err.localizedDescription];
            return;
        }
        if (![resp[@"ok"] boolValue]) {
            NSString *message = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.";
            [self_ showAlertWithTitle:@"Install Failed" message:message];
            [self_ reloadList];
            return;
        }
        NSDictionary *record = [resp[@"record"] isKindOfClass:NSDictionary.class] ? resp[@"record"] : @{};
        NSString *name = [record[@"name"] isKindOfClass:NSString.class] ? record[@"name"] : displayName;
        NSNumber *count = [record[@"descriptorCount"] isKindOfClass:NSNumber.class] ? record[@"descriptorCount"] : @1;
        NSMutableString *message = [NSMutableString stringWithFormat:
            @"“%@” is installed — %@ descriptor%@ added to PosterBoard.\n\nPosterBoard was restarted. If it does not show up under Add New Wallpaper → Collections, tap Refresh Collections in the … menu or respring.",
            name, count, count.integerValue == 1 ? @"" : @"s"];
        NSArray *warnings = [resp[@"warnings"] isKindOfClass:NSArray.class] ? resp[@"warnings"] : nil;
        if (warnings.count > 0) {
            [message appendFormat:@"\n\nNotes:\n%@", [warnings componentsJoinedByString:@"\n"]];
        }
        [self_ showAlertWithTitle:@"Installed" message:message offerRespring:YES];
        [self_ reloadList];
    }];
}

#pragma mark - Rebuild

- (void)confirmRebuildItem:(NSDictionary *)item {
    if (self.busy || ![item[@"managed"] boolValue]) return;
    NSString *name = [item[@"name"] isKindOfClass:NSString.class] ? item[@"name"] : @"this wallpaper";
    NSString *key = [item[@"key"] isKindOfClass:NSString.class] ? item[@"key"] : nil;
    if (!key.length) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Rebuild “%@”?", name]
                                                                   message:@"This extracts every CAML layer, recomposes the descriptor at the same coordinates, repacks a fresh .tendies archive for this device, and restarts PosterBoard. The original archive is kept."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Rebuild" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [weakSelf rebuildKey:key];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)rebuildKey:(NSString *)key {
    if (self.busy) return;
    [self setBusy:YES text:@"Rebuilding wallpaper…"];
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"rebuild", @"key": key }
                       completion:^(NSDictionary *resp, NSError *err) {
        TMWallpapersViewController *self_ = weakSelf;
        if (!self_) return;
        [self_ setBusy:NO text:nil];
        if (err) {
            [self_ showAlertWithTitle:@"Rebuild Failed" message:err.localizedDescription];
            [self_ reloadList];
            return;
        }
        if (![resp[@"ok"] boolValue]) {
            NSString *message = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.";
            [self_ showAlertWithTitle:@"Rebuild Failed" message:message];
            [self_ reloadList];
            return;
        }
        NSDictionary *record = [resp[@"record"] isKindOfClass:NSDictionary.class] ? resp[@"record"] : @{};
        NSString *name = [record[@"name"] isKindOfClass:NSString.class] ? record[@"name"] : @"Wallpaper";
        NSNumber *count = [record[@"descriptorCount"] isKindOfClass:NSNumber.class] ? record[@"descriptorCount"] : @1;
        NSString *source = [resp[@"source"] isEqualToString:@"archive"]
            ? @"from the stored archive"
            : @"in place";
        NSNumber *layers = [resp[@"recomposedLayers"] isKindOfClass:NSNumber.class] ? resp[@"recomposedLayers"] : @0;
        NSString *rebuiltArchive = [resp[@"rebuiltArchive"] isKindOfClass:NSString.class] ? resp[@"rebuiltArchive"] : nil;
        NSMutableString *message = [NSMutableString stringWithFormat:
            @"“%@” was rebuilt %@ — %@ descriptor%@ re-keyed and normalized for this device, %@ CAML layer%@ recomposed at their original coordinates%@.\n\nPosterBoard was restarted. If it does not show up under Add New Wallpaper → Collections, tap Refresh Collections in the … menu or respring.",
            name, source, count, count.integerValue == 1 ? @"" : @"s",
            layers, layers.integerValue == 1 ? @"" : @"s",
            rebuiltArchive.length ? [NSString stringWithFormat:@" and repacked into %@", rebuiltArchive] : @" and repacked into a fresh .tendies archive"];
        NSArray *warnings = [resp[@"warnings"] isKindOfClass:NSArray.class] ? resp[@"warnings"] : nil;
        if (warnings.count > 0) {
            [message appendFormat:@"\n\nNotes:\n%@", [warnings componentsJoinedByString:@"\n"]];
        }
        [self_ showAlertWithTitle:@"Rebuilt" message:message offerRespring:YES];
        [self_ reloadList];
    }];
}

#pragma mark - Restore

- (void)confirmRestoreItem:(NSDictionary *)item {
    if (self.busy || ![item[@"managed"] boolValue] || ![item[@"canRestore"] boolValue]) return;
    NSString *name = [item[@"name"] isKindOfClass:NSString.class] ? item[@"name"] : @"this wallpaper";
    NSString *key = [item[@"key"] isKindOfClass:NSString.class] ? item[@"key"] : nil;
    if (!key.length) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Restore “%@”?", name]
                                                                   message:@"This reverses the last rebuild and puts the previous installed descriptor files back. The saved restore point is consumed, then PosterBoard is restarted."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Restore" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [weakSelf restoreKey:key];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)restoreKey:(NSString *)key {
    if (self.busy) return;
    [self setBusy:YES text:@"Restoring wallpaper…"];
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"restore", @"key": key }
                       completion:^(NSDictionary *resp, NSError *err) {
        TMWallpapersViewController *self_ = weakSelf;
        if (!self_) return;
        [self_ setBusy:NO text:nil];
        if (err) {
            [self_ showAlertWithTitle:@"Restore Failed" message:err.localizedDescription];
            [self_ reloadList];
            return;
        }
        if (![resp[@"ok"] boolValue]) {
            NSString *message = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.";
            [self_ showAlertWithTitle:@"Restore Failed" message:message];
            [self_ reloadList];
            return;
        }
        NSDictionary *record = [resp[@"record"] isKindOfClass:NSDictionary.class] ? resp[@"record"] : @{};
        NSString *name = [record[@"name"] isKindOfClass:NSString.class] ? record[@"name"] : @"Wallpaper";
        NSNumber *count = [record[@"descriptorCount"] isKindOfClass:NSNumber.class] ? record[@"descriptorCount"] : @1;
        NSMutableString *message = [NSMutableString stringWithFormat:
            @"“%@” was restored — %@ descriptor%@ put back as they were before the last rebuild.\n\nThe saved restore point was consumed. PosterBoard was restarted. If it does not show up under Add New Wallpaper → Collections, tap Refresh Collections in the … menu or respring.",
            name, count, count.integerValue == 1 ? @"" : @"s"];
        NSArray *warnings = [resp[@"warnings"] isKindOfClass:NSArray.class] ? resp[@"warnings"] : nil;
        if (warnings.count > 0) {
            [message appendFormat:@"\n\nNotes:\n%@", [warnings componentsJoinedByString:@"\n"]];
        }
        [self_ showAlertWithTitle:@"Restored" message:message offerRespring:YES];
        [self_ reloadList];
    }];
}

#pragma mark - Removal + destructive actions

- (void)confirmRemoveItem:(NSDictionary *)item {
    if (self.busy) return;
    BOOL managed = [item[@"managed"] boolValue];
    NSString *name = [item[@"name"] isKindOfClass:NSString.class] ? item[@"name"] : @"this wallpaper";
    NSString *title = managed ? [NSString stringWithFormat:@"Remove “%@”?", name] : @"Delete Descriptor?";
    NSString *message = managed
        ? @"This deletes the wallpaper's descriptor from PosterBoard. PosterBoard will be restarted to reload Collections."
        : @"This descriptor was not installed by Tendies. Deleting it removes it from PosterBoard directly.";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Remove" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        NSString *key = item[@"key"];
        if ([key isKindOfClass:NSString.class]) [weakSelf removeKeys:@[ key ]];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)removeKeys:(NSArray<NSString *> *)keys {
    [self setBusy:YES text:@"Removing wallpaper…"];
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"remove", @"keys": keys }
                       completion:^(NSDictionary *resp, NSError *err) {
        TMWallpapersViewController *self_ = weakSelf;
        if (!self_) return;
        [self_ setBusy:NO text:nil];
        if (err) {
            [self_ showAlertWithTitle:@"Remove Failed" message:err.localizedDescription];
            [self_ reloadList];
            return;
        }
        if (![resp[@"ok"] boolValue]) {
            NSString *message = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.";
            [self_ showAlertWithTitle:@"Remove Failed" message:message];
            [self_ reloadList];
            return;
        }
        NSNumber *removed = [resp[@"removed"] isKindOfClass:NSNumber.class] ? resp[@"removed"] : @0;
        NSArray *errors = [resp[@"errors"] isKindOfClass:NSArray.class] ? resp[@"errors"] : nil;
        if (removed.integerValue > 0) {
            [self_ applyLocalRemovalForKeys:keys];
        }
        [self_ reloadList];
        if (errors.count > 0) {
            NSString *message = [NSString stringWithFormat:@"Removed %@ descriptor%@.\n\n%@",
                                 removed, removed.integerValue == 1 ? @"" : @"s", [errors componentsJoinedByString:@"\n"]];
            [self_ showAlertWithTitle:@"Removed With Issues" message:message offerRespring:removed.integerValue > 0];
        } else {
            NSString *message = [NSString stringWithFormat:@"Removed %@ descriptor%@.\n\nPosterBoard was restarted. If the change does not appear, tap Refresh Collections in the … menu or respring.",
                                 removed, removed.integerValue == 1 ? @"" : @"s"];
            [self_ showAlertWithTitle:@"Removed" message:message];
        }
    }];
}

- (void)confirmRemoveAllManaged {
    if (self.busy || self.managedItems.count == 0) return;
    NSUInteger count = self.managedItems.count;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Remove All Installed Wallpapers?"
                                                                   message:[NSString stringWithFormat:
        @"This deletes every wallpaper installed by Tendies (%lu pack%@). PosterBoard will be restarted to reload Collections.",
        (unsigned long)count, count == 1 ? @"" : @"s"]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Remove All" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [weakSelf performResetScope:@"managed" busyText:@"Removing wallpapers…" successTitle:@"Removed"];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)performCollectionsRefresh {
    if (self.busy) return;
    [self setBusy:YES text:@"Refreshing Collections…"];
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"reset", @"scope": @"collections" }
                       completion:^(NSDictionary *resp, NSError *err) {
        TMWallpapersViewController *self_ = weakSelf;
        if (!self_) return;
        if (err || ![resp[@"ok"] boolValue]) {
            [self_ setBusy:NO text:nil];
            NSString *message = err ? err.localizedDescription
                : ([resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.");
            [self_ showAlertWithTitle:@"Refresh Failed" message:message];
            return;
        }
        TMTriggerCollectionsRefreshAsync(^(BOOL triggered) {
            TMWallpapersViewController *syncSelf = weakSelf;
            if (!syncSelf) return;
            [syncSelf setBusy:NO text:nil];
            if (triggered) {
                [syncSelf showAlertWithTitle:@"Collections Refreshed"
                                     message:@"PosterBoard was restarted and asked to reload Collections. New wallpapers can take a few minutes to appear under Add New Wallpaper → Collections."];
            } else {
                [syncSelf showAlertWithTitle:@"Refresh Requested"
                                     message:@"PosterBoard was restarted and its reload flags were reset. New wallpapers can take a few minutes to appear; if they do not, respring or reboot."
                              offerRespring:YES];
            }
            [syncSelf reloadList];
        });
    }];
}

- (void)performResetScope:(NSString *)scope busyText:(NSString *)busyText successTitle:(NSString *)successTitle {
    [self setBusy:YES text:busyText];
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"reset", @"scope": scope }
                       completion:^(NSDictionary *resp, NSError *err) {
        TMWallpapersViewController *self_ = weakSelf;
        if (!self_) return;
        [self_ setBusy:NO text:nil];
        if (err) {
            [self_ showAlertWithTitle:@"Reset Failed" message:err.localizedDescription];
            return;
        }
        if (![resp[@"ok"] boolValue]) {
            NSString *message = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.";
            [self_ showAlertWithTitle:@"Reset Failed" message:message];
            return;
        }
        NSNumber *removed = [resp[@"removed"] isKindOfClass:NSNumber.class] ? resp[@"removed"] : @0;
        if ([scope isEqualToString:@"managed"]) {
            self_.managedItems = @[];
            [self_.tableView reloadData];
            [self_ updateViewState];
        }
        [self_ reloadList];
        NSString *message = [NSString stringWithFormat:@"Removed %@ descriptor%@.\n\nPosterBoard was restarted. If the change does not appear, tap Refresh Collections in the … menu or respring.",
                             removed, removed.integerValue == 1 ? @"" : @"s"];
        [self_ showAlertWithTitle:successTitle message:message];
    }];
}

- (NSString *)deviceModelIdentifier {
    struct utsname info;
    if (uname(&info) == 0) {
        NSString *machine = [NSString stringWithUTF8String:info.machine];
        if (machine.length) return machine;
    }
    return @"?";
}

- (NSString *)logicalScreenClass {
    UIScreen *screen = UIScreen.mainScreen;
    CGRect bounds = screen.bounds;
    CGFloat width = MIN(bounds.size.width, bounds.size.height);
    CGFloat height = MAX(bounds.size.width, bounds.size.height);
    CGFloat scale = screen.scale;
    if (width <= 0 || height <= 0 || scale <= 0) return nil;
    NSString *suffix = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? @"ipad" : @"iphone";
    return [NSString stringWithFormat:@"%.0fw-%.0fh@%.0fx~%@", width, height, scale, suffix];
}

- (void)performRespring {
    if (self.busy) return;
    [self setBusy:YES text:@"Respringing…"];
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"respring" } completion:^(NSDictionary *resp, NSError *err) {
        TMWallpapersViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        if (err || ![resp[@"ok"] boolValue]) {
            [strongSelf setBusy:NO text:nil];
            NSString *message = err ? err.localizedDescription
                : ([resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Could not respring.");
            [strongSelf showAlertWithTitle:@"Respring Failed" message:message];
        }
        // On success SpringBoard is dying; wait to be killed rather than clearing the HUD.
    }];
}

- (void)confirmRespring {
    if (self.busy) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Respring?"
                                                                   message:@"Closes all apps and restarts SpringBoard. Use this if new wallpapers don't appear."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Respring" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [weakSelf performRespring];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Alerts

- (void)showAlertWithTitle:(NSString *)title message:(nullable NSString *)message {
    [self showAlertWithTitle:title message:message offerRespring:NO];
}

- (void)showAlertWithTitle:(NSString *)title
                   message:(nullable NSString *)message
             offerRespring:(BOOL)offer {
    void (^present)(void) = ^{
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
    };
    if ([NSThread isMainThread]) present();
    else dispatch_async(dispatch_get_main_queue(), present);
}

@end

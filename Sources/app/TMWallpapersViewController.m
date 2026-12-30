#import "TMWallpapersViewController.h"
#import "TMClient.h"
#import "TMCollectionsRefresh.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <sys/utsname.h>

static NSString *const kTMPasteEndpoint = @"https://paste.rs/";
static NSString *const kTMDpasteEndpoint = @"https://dpaste.com/api/v2/";

static NSString *TMPercentEncode(NSString *string) {
    static NSCharacterSet *allowed = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSCharacterSet characterSetWithCharactersInString:
                   @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    return [string stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static NSError *TMUploadError(NSString *message) {
    return [NSError errorWithDomain:@"TendiesManagerUploadErrorDomain"
                               code:1
                           userInfo:@{ NSLocalizedDescriptionKey: message }];
}

static NSString *TMValidatedPasteURL(NSString *body, NSString *expectedHost) {
    NSString *trimmed = [body stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0 || trimmed.length > 4096) return nil;
    NSURLComponents *components = [NSURLComponents componentsWithString:trimmed];
    if (![components.scheme isEqualToString:@"https"]) return nil;
    if (![components.host isEqualToString:expectedHost]) return nil;
    if (components.path.length <= 1) return nil;
    return trimmed;
}

@interface TMWallpapersViewController () <UIDocumentPickerDelegate>

@property (nonatomic, strong) TMClient *client;
@property (nonatomic, copy) NSArray<NSDictionary *> *managedItems;
@property (nonatomic, copy) NSArray<NSDictionary *> *unmanagedItems;
@property (nonatomic, assign) BOOL showUnmanaged;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, assign) BOOL refreshing;
@property (nonatomic, copy, nullable) NSString *daemonError;

@property (nonatomic, strong) UIBarButtonItem *addButton;
@property (nonatomic, strong) UIBarButtonItem *menuButton;
@property (nonatomic, strong) UILabel *statusLabel;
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

    self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;
    self.tableView.sectionHeaderTopPadding = 10;

    self.addButton = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                                   target:self
                                                                   action:@selector(didTapAdd)];
    self.addButton.accessibilityLabel = @"Import .tendies";
    self.menuButton = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                                                       menu:[self buildMenu]];
    self.menuButton.accessibilityLabel = @"More actions";
    self.navigationItem.rightBarButtonItems = @[ self.addButton, self.menuButton ];

    self.refreshControl = [[UIRefreshControl alloc] init];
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

    UIAction *diagnostics = [UIAction actionWithTitle:@"Diagnostics…"
                                                image:[UIImage systemImageNamed:@"info.circle"]
                                           identifier:nil
                                              handler:^(UIAction *a) { [weakSelf showDiagnostics]; }];

    UIAction *sendLogs = [UIAction actionWithTitle:@"Send Logs to Dev…"
                                             image:[UIImage systemImageNamed:@"paperplane"]
                                        identifier:nil
                                           handler:^(UIAction *a) { [weakSelf sendLogsToDev]; }];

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
                        children:@[ refresh, toggle, diagnostics, sendLogs, removeAll, refreshCollections, respring ]];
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
    if (self.busy || self.refreshing) {
        [self.refreshControl endRefreshing];
        return;
    }
    self.refreshing = YES;
    __weak typeof(self) weakSelf = self;
    NSMutableDictionary *listRequest = [@{ @"op": @"list" } mutableCopy];
    NSString *listScreenClass = [self logicalScreenClass];
    if (listScreenClass.length) listRequest[@"screenClass"] = listScreenClass;
    NSString *listDeviceModel = [self deviceModelIdentifier];
    if (listDeviceModel.length) listRequest[@"deviceModel"] = listDeviceModel;
    [self.client sendRequestAsync:listRequest completion:^(NSDictionary *resp, NSError *err) {
        TMWallpapersViewController *self_ = weakSelf;
        if (!self_) return;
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
            // If PosterBoard had nothing unmanaged and nothing managed, keep arrays empty.
        }
        [self_.tableView reloadData];
        [self_ updateViewState];
    }];
}

#pragma mark - State + empties

- (void)updateViewState {
    BOOL hasManaged = self.managedItems.count > 0;
    BOOL hasUnmanaged = self.showUnmanaged && self.unmanagedItems.count > 0;

    if (self.daemonError) {
        self.tableView.backgroundView = [self emptyStateViewWithTitle:@"Can't Load Wallpapers"
                                                              message:self.daemonError
                                                              spinner:NO
                                                                retry:YES];
    } else if (self.loading && !hasManaged && !hasUnmanaged) {
        self.tableView.backgroundView = [self emptyStateViewWithTitle:@"Loading…"
                                                              message:nil
                                                              spinner:YES
                                                                retry:NO];
    } else if (!hasManaged && !hasUnmanaged) {
        NSString *message = self.showUnmanaged
            ? @"PosterBoard has no descriptors yet. Tap + to import a .tendies wallpaper pack."
            : @"Tap + to import a .tendies wallpaper pack.";
        self.tableView.backgroundView = [self emptyStateViewWithTitle:@"No Wallpapers Yet"
                                                              message:message
                                                              spinner:NO
                                                                retry:NO];
    } else {
        self.tableView.backgroundView = nil;
    }
    self.tableView.separatorStyle = (self.daemonError || (!hasManaged && !hasUnmanaged))
        ? UITableViewCellSeparatorStyleNone
        : UITableViewCellSeparatorStyleSingleLine;

    if (self.daemonError) {
        self.statusLabel.text = @"tendiesd unavailable";
    } else {
        NSUInteger other = self.unmanagedItems.count;
        self.statusLabel.text = [NSString stringWithFormat:@"%@ installed · %lu other descriptor%@ in PosterBoard",
                                 @(self.managedItems.count), (unsigned long)other, other == 1 ? @"" : @"s"];
    }

    self.tableView.userInteractionEnabled = !self.busy;
    self.addButton.enabled = !self.busy;
    self.menuButton.enabled = !self.busy;
    self.refreshControl.enabled = !self.busy;

    [self rebuildMenu];
    if (self.busy) [self.refreshControl endRefreshing];
}

- (void)installStatusHeader {
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 36)];
    header.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    label.textColor = UIColor.secondaryLabelColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 2;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    [header addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [label.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:20],
        [label.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-20]
    ]];
    self.statusLabel = label;
    self.tableView.tableHeaderView = header;
}

- (UIView *)emptyStateViewWithTitle:(NSString *)title
                            message:(nullable NSString *)message
                            spinner:(BOOL)spinner
                              retry:(BOOL)retry {
    UIView *container = [[UIView alloc] initWithFrame:self.tableView.bounds];
    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentFill;
    stack.spacing = 10;
    [container addSubview:stack];

    if (spinner) {
        UIActivityIndicatorView *spinnerView = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        [spinnerView startAnimating];
        [stack addArrangedSubview:spinnerView];
    }

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = title;
    titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle3];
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
        UIButton *retryButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [retryButton setTitle:@"Retry" forState:UIControlStateNormal];
        retryButton.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        [retryButton addTarget:self action:@selector(reloadList) forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:retryButton];
    }

    [NSLayoutConstraint activateConstraints:@[
        [stack.centerYAnchor constraintEqualToAnchor:container.centerYAnchor constant:-30],
        [stack.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:32],
        [stack.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-32]
    ]];
    return container;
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
        [self.hud.widthAnchor constraintEqualToConstant:210],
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
        return @"Swipe left on a wallpaper to remove it. Respring after changes to refresh the wallpaper picker.";
    }
    if (!self.showUnmanaged || self.unmanagedItems.count == 0) return nil;
    return @"These descriptors were not installed by Tendies. Swipe left to delete one directly from PosterBoard.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *identifier = @"WallpaperCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:identifier];
    }
    NSDictionary *item = [self itemAtIndexPath:indexPath];
    if (!item) return cell;

    BOOL managed = [item[@"managed"] boolValue];
    NSString *name = [item[@"name"] isKindOfClass:NSString.class] ? item[@"name"] : @"Wallpaper";
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    cell.textLabel.text = managed ? name : [self shortenedFolderName:name];

    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.text = [self subtitleForItem:item];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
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
        return [NSString stringWithFormat:@"%@ · %@ descriptor%@ · %@",
                label, count, count.integerValue == 1 ? @"" : @"s", dateText];
    }
    return [NSString stringWithFormat:@"%@ · not installed by Tendies · %@", label, dateText];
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
    UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:@[ remove ]];
    config.performsFirstActionWithFullSwipe = NO;
    return config;
}

#pragma mark - Import

- (void)didTapAdd {
    if (self.busy) return;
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
        TMTriggerCollectionsRefresh();
        NSMutableString *message = [NSMutableString stringWithFormat:
            @"“%@” is installed — %@ descriptor%@ added to PosterBoard.\n\nPosterBoard was restarted and Collections is reloading. It can take a few minutes to appear under Add New Wallpaper → Collections. If it does not show up, tap Refresh Collections in the … menu or reboot.",
            name, count, count.integerValue == 1 ? @"" : @"s"];
        NSArray *warnings = [resp[@"warnings"] isKindOfClass:NSArray.class] ? resp[@"warnings"] : nil;
        if (warnings.count > 0) {
            [message appendFormat:@"\n\nNotes:\n%@", [warnings componentsJoinedByString:@"\n"]];
        }
        [self_ showAlertWithTitle:@"Installed" message:message offerRespring:YES];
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
            return;
        }
        if (![resp[@"ok"] boolValue]) {
            NSString *message = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.";
            [self_ showAlertWithTitle:@"Remove Failed" message:message];
            return;
        }
        NSNumber *removed = [resp[@"removed"] isKindOfClass:NSNumber.class] ? resp[@"removed"] : @0;
        NSArray *errors = [resp[@"errors"] isKindOfClass:NSArray.class] ? resp[@"errors"] : nil;
        if (removed.integerValue > 0) TMTriggerCollectionsRefresh();
        if (errors.count > 0) {
            NSString *message = [NSString stringWithFormat:@"Removed %@ descriptor%@.\n\n%@",
                                 removed, removed.integerValue == 1 ? @"" : @"s", [errors componentsJoinedByString:@"\n"]];
            [self_ showAlertWithTitle:@"Removed With Issues" message:message offerRespring:removed.integerValue > 0];
        } else {
            NSString *message = [NSString stringWithFormat:@"Removed %@ descriptor%@.\n\nPosterBoard was restarted and Collections is reloading. The change can take a few minutes to appear.",
                                 removed, removed.integerValue == 1 ? @"" : @"s"];
            [self_ showAlertWithTitle:@"Removed" message:message];
        }
        [self_ reloadList];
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
        BOOL triggered = TMTriggerCollectionsRefresh();
        [self_ setBusy:NO text:nil];
        if (triggered) {
            [self_ showAlertWithTitle:@"Collections Refreshed"
                              message:@"PosterBoard was restarted and asked to reload Collections. New wallpapers can take a few minutes to appear under Add New Wallpaper → Collections."];
        } else {
            [self_ showAlertWithTitle:@"Refresh Requested"
                              message:@"PosterBoard was restarted and its reload flags were reset. New wallpapers can take a few minutes to appear; if they do not, respring or reboot."
                       offerRespring:YES];
        }
        [self_ reloadList];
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
        if (removed.integerValue > 0) TMTriggerCollectionsRefresh();
        NSString *message = [NSString stringWithFormat:@"Removed %@ descriptor%@.\n\nPosterBoard was restarted and Collections is reloading. The change can take a few minutes to appear.",
                             removed, removed.integerValue == 1 ? @"" : @"s"];
        [self_ showAlertWithTitle:successTitle message:message];
        [self_ reloadList];
    }];
}

- (NSString *)formatDiagnostics:(NSDictionary *)resp {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *version = [resp[@"version"] isKindOfClass:NSString.class] ? resp[@"version"] : @"?";
    NSNumber *schema = [resp[@"manifestSchema"] isKindOfClass:NSNumber.class] ? resp[@"manifestSchema"] : @0;
    [lines addObject:[NSString stringWithFormat:@"Daemon %@ · manifest schema %@", version, schema]];

    if ([resp[@"pbFound"] boolValue]) {
        NSString *container = [resp[@"pbContainer"] isKindOfClass:NSString.class] ? resp[@"pbContainer"] : @"?";
        [lines addObject:[@"PosterBoard: " stringByAppendingString:container]];
    } else {
        NSString *pbError = [resp[@"pbError"] isKindOfClass:NSString.class] ? resp[@"pbError"] : @"not found";
        [lines addObject:[@"PosterBoard: " stringByAppendingString:pbError]];
    }
    if ([resp[@"extensionsRoot"] isKindOfClass:NSString.class]) {
        [lines addObject:[NSString stringWithFormat:@"Extensions root: %@",
                          [resp[@"extensionsRootExists"] boolValue] ? @"present" : @"missing"]];
    }

    NSArray *extensions = [resp[@"extensions"] isKindOfClass:NSArray.class] ? resp[@"extensions"] : @[];
    if (extensions.count == 0) {
        [lines addObject:@"Extensions: no descriptor directories found"];
    }
    for (NSDictionary *summary in extensions) {
        if (![summary isKindOfClass:NSDictionary.class]) continue;
        NSString *ext = [summary[@"extension"] isKindOfClass:NSString.class] ? summary[@"extension"] : @"?";
        NSNumber *count = [summary[@"descriptorCount"] isKindOfClass:NSNumber.class] ? summary[@"descriptorCount"] : @0;
        NSArray<NSString *> *ids = [summary[@"numericIDs"] isKindOfClass:NSArray.class] ? summary[@"numericIDs"] : @[];
        NSUInteger shown = MIN(ids.count, (NSUInteger)12);
        NSString *idText = shown ? [[ids subarrayWithRange:NSMakeRange(0, shown)] componentsJoinedByString:@", "] : @"none";
        if (ids.count > shown) idText = [idText stringByAppendingFormat:@" (+%lu more)", (unsigned long)(ids.count - shown)];
        [lines addObject:[NSString stringWithFormat:@"%@: %@ desc · IDs %@", ext, count, idText]];
    }

    NSNumber *packs = [resp[@"manifestPacks"] isKindOfClass:NSNumber.class] ? resp[@"manifestPacks"] : @0;
    NSNumber *entries = [resp[@"manifestEntries"] isKindOfClass:NSNumber.class] ? resp[@"manifestEntries"] : @0;
    NSNumber *live = [resp[@"liveManagedEntries"] isKindOfClass:NSNumber.class] ? resp[@"liveManagedEntries"] : @0;
    NSNumber *missing = [resp[@"missingManagedEntries"] isKindOfClass:NSNumber.class] ? resp[@"missingManagedEntries"] : @0;
    [lines addObject:[NSString stringWithFormat:@"Manifest: %@ pack%@ · %@ entries · %@ live · %@ missing",
                      packs, packs.integerValue == 1 ? @"" : @"s", entries, live, missing]];

    NSDictionary *pc = [resp[@"prefsContainer"] isKindOfClass:NSDictionary.class] ? resp[@"prefsContainer"] : @{};
    NSDictionary *pg = [resp[@"prefsGlobal"] isKindOfClass:NSDictionary.class] ? resp[@"prefsGlobal"] : @{};
    [lines addObject:[NSString stringWithFormat:@"Prefs reset/locale — container: %@/%@ (file %@) · global: %@/%@ (file %@)",
                      [pc[@"resetProtections"] boolValue] ? @"yes" : @"no",
                      [pc[@"localeDidChange"] boolValue] ? @"yes" : @"no",
                      [pc[@"exists"] boolValue] ? @"found" : @"missing",
                      [pg[@"resetProtections"] boolValue] ? @"yes" : @"no",
                      [pg[@"localeDidChange"] boolValue] ? @"yes" : @"no",
                      [pg[@"exists"] boolValue] ? @"found" : @"missing"]];
    return [lines componentsJoinedByString:@"\n"];
}

- (void)showDiagnostics {
    if (self.busy) return;
    [self setBusy:YES text:@"Reading diagnostics…"];
    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:@{ @"op": @"diagnostics" } completion:^(NSDictionary *resp, NSError *err) {
        TMWallpapersViewController *self_ = weakSelf;
        if (!self_) return;
        [self_ setBusy:NO text:nil];
        if (err || ![resp[@"ok"] boolValue]) {
            NSString *message = err ? err.localizedDescription
                : ([resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.");
            [self_ showAlertWithTitle:@"Diagnostics Failed" message:message];
            return;
        }
        NSString *text = [self_ formatDiagnostics:resp];
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Diagnostics"
                                                                       message:text
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Copy" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            UIPasteboard.generalPasteboard.string = text;
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
        [self_ presentViewController:alert animated:YES completion:nil];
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

- (void)postLogBody:(NSData *)body
        contentType:(NSString *)contentType
              toURL:(NSURL *)url
       expectedHost:(NSString *)expectedHost
         completion:(void (^)(NSString *urlString, NSError *error))completion {
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = 30;
    config.timeoutIntervalForResource = 60;
    config.HTTPAdditionalHeaders = @{ @"User-Agent": @"TendiesManager/1.4.10" };
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:30];
    request.HTTPMethod = @"POST";
    request.HTTPBody = body;
    [request setValue:contentType forHTTPHeaderField:@"Content-Type"];

    NSURLSessionDataTask *task = [session dataTaskWithRequest:request
                                           completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        [session finishTasksAndInvalidate];
        if (error) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
            return;
        }
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? [(NSHTTPURLResponse *)response statusCode] : 0;
        NSString *text = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (status < 200 || status >= 300) {
            NSString *message = [NSString stringWithFormat:@"Upload server returned HTTP %ld.", (long)status];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, TMUploadError(message)); });
            return;
        }
        NSString *validated = TMValidatedPasteURL(text, expectedHost);
        if (!validated) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, TMUploadError(@"Upload server returned an unexpected response."));
            });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(validated, nil); });
    }];
    [task resume];
}

- (void)uploadLogText:(NSString *)text completion:(void (^)(NSString *urlString, NSError *error))completion {
    NSData *pasteBody = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!pasteBody) {
        completion(nil, TMUploadError(@"Could not encode the log bundle."));
        return;
    }
    [self postLogBody:pasteBody
          contentType:@"text/plain; charset=utf-8"
                toURL:[NSURL URLWithString:kTMPasteEndpoint]
         expectedHost:@"paste.rs"
           completion:^(NSString *urlString, NSError *error) {
        if (urlString.length) {
            completion(urlString, nil);
            return;
        }
        NSString *encoded = [@"syntax=text&expiry_days=14&content=" stringByAppendingString:TMPercentEncode(text)];
        NSData *dpasteBody = [encoded dataUsingEncoding:NSUTF8StringEncoding];
        [self postLogBody:dpasteBody
              contentType:@"application/x-www-form-urlencoded; charset=utf-8"
                    toURL:[NSURL URLWithString:kTMDpasteEndpoint]
             expectedHost:@"dpaste.com"
               completion:completion];
    }];
}

- (NSURL *)githubIssueURLForLogURL:(NSString *)logURL {
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *version = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
    NSString *build = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?";
    NSString *ios = UIDevice.currentDevice.systemVersion ?: @"?";
    NSString *device = [self deviceModelIdentifier];
    NSString *title = [NSString stringWithFormat:@"Log bundle %@ (%@) — %@ iOS %@", version, build, device, ios];
    NSString *body = [NSString stringWithFormat:
        @"Log bundle: %@\n\nApp: %@ (%@)\niOS: %@\nDevice: %@\n\nWhat I did:\n- \n\nWhat happened:\n- \n",
        logURL, version, build, ios, device];
    NSString *issue = [NSString stringWithFormat:
        @"https://github.com/notoriousnick04/tendies-manager/issues/new?title=%@&body=%@",
        TMPercentEncode(title), TMPercentEncode(body)];
    return [NSURL URLWithString:issue];
}

- (void)sendLogsToDev {
    if (self.busy) return;
    [self setBusy:YES text:@"Collecting logs…"];

    NSBundle *bundle = NSBundle.mainBundle;
    NSString *version = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
    NSString *build = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?";
    UIDevice *device = UIDevice.currentDevice;
    CGRect bounds = UIScreen.mainScreen.bounds;
    NSString *screen = [NSString stringWithFormat:@"%.0fx%.0f@%.1fx", bounds.size.width, bounds.size.height, UIScreen.mainScreen.scale];
    NSDictionary *request = @{
        @"op": @"collectlogs",
        @"appVersion": version,
        @"appBuild": build,
        @"appiOS": device.systemVersion ?: @"?",
        @"appDevice": [self deviceModelIdentifier],
        @"appScreen": screen,
        @"deviceModel": [self deviceModelIdentifier],
        @"screenClass": [self logicalScreenClass] ?: @"?"
    };

    __weak typeof(self) weakSelf = self;
    [self.client sendRequestAsync:request completion:^(NSDictionary *resp, NSError *err) {
        TMWallpapersViewController *self_ = weakSelf;
        if (!self_) return;
        if (err || ![resp[@"ok"] boolValue]) {
            [self_ setBusy:NO text:nil];
            NSString *message = err ? err.localizedDescription
                : ([resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.");
            [self_ showAlertWithTitle:@"Could Not Collect Logs" message:message];
            return;
        }
        NSString *text = [resp[@"text"] isKindOfClass:NSString.class] ? resp[@"text"] : nil;
        if (text.length == 0) {
            [self_ setBusy:NO text:nil];
            [self_ showAlertWithTitle:@"Could Not Collect Logs" message:@"The daemon returned an empty log bundle."];
            return;
        }
        [self_ setBusy:YES text:@"Uploading logs…"];
        [self_ uploadLogText:text completion:^(NSString *urlString, NSError *uploadError) {
            TMWallpapersViewController *self__ = weakSelf;
            if (!self__) return;
            [self__ setBusy:NO text:nil];
            if (urlString.length == 0) {
                NSString *message = uploadError ? uploadError.localizedDescription : @"The log upload failed.";
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Log Upload Failed"
                                                                               message:message
                                                                        preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"Copy Log Bundle" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                    UIPasteboard.generalPasteboard.string = text;
                }]];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
                [self__ presentViewController:alert animated:YES completion:nil];
                return;
            }
            UIPasteboard.generalPasteboard.string = urlString;
            NSURL *issueURL = [self__ githubIssueURLForLogURL:urlString];
            NSString *message = [NSString stringWithFormat:@"Uploaded and copied to the clipboard:\n%@\n\nTap Open GitHub Issue, then submit the issue so I can read the log bundle.", urlString];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Logs Uploaded"
                                                                           message:message
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            UIAlertAction *open = [UIAlertAction actionWithTitle:@"Open GitHub Issue" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                if (issueURL) [[UIApplication sharedApplication] openURL:issueURL options:@{} completionHandler:nil];
            }];
            [alert addAction:open];
            [alert addAction:[UIAlertAction actionWithTitle:@"Copy Link" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                UIPasteboard.generalPasteboard.string = urlString;
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"Done" style:UIAlertActionStyleCancel handler:nil]];
            alert.preferredAction = open;
            [self__ presentViewController:alert animated:YES completion:nil];
        }];
    }];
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

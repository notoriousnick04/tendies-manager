#import "TMWallpapersViewController.h"
#import "TMClient.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface TMWallpapersViewController () <UIDocumentPickerDelegate>

@property (nonatomic, strong) TMClient *client;
@property (nonatomic, copy) NSArray<NSDictionary *> *managedItems;
@property (nonatomic, copy) NSArray<NSDictionary *> *unmanagedItems;
@property (nonatomic, assign) BOOL showUnmanaged;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, assign) BOOL refreshing;
@property (nonatomic, assign) BOOL didInitialLoad;
@property (nonatomic, copy, nullable) NSString *daemonError;

@property (nonatomic, strong) UIBarButtonItem *addButton;
@property (nonatomic, strong) UIBarButtonItem *menuButton;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIView *hud;
@property (nonatomic, strong) UILabel *hudLabel;
@property (nonatomic, strong) UIActivityIndicatorView *hudSpinner;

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
    if (!self.didInitialLoad) {
        self.didInitialLoad = YES;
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

    UIAction *removeAll = [UIAction actionWithTitle:@"Remove All Installed…"
                                              image:[UIImage systemImageNamed:@"trash"]
                                         identifier:nil
                                            handler:^(UIAction *a) { [weakSelf confirmRemoveAllManaged]; }];
    removeAll.attributes = UIMenuElementAttributesDestructive;
    if (!hasManaged) removeAll.attributes |= UIMenuElementAttributesDisabled;

    UIAction *reset = [UIAction actionWithTitle:@"Reset Collections…"
                                          image:[UIImage systemImageNamed:@"exclamationmark.triangle"]
                                     identifier:nil
                                        handler:^(UIAction *a) { [weakSelf confirmResetCollections]; }];
    reset.attributes = UIMenuElementAttributesDestructive;

    UIAction *respring = [UIAction actionWithTitle:@"Respring"
                                             image:[UIImage systemImageNamed:@"arrow.counterclockwise"]
                                        identifier:nil
                                           handler:^(UIAction *a) { [weakSelf confirmRespring]; }];

    return [UIMenu menuWithTitle:@""
                        children:@[ refresh, toggle, removeAll, reset, respring ]];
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
    [self.client sendRequestAsync:@{ @"op": @"list" } completion:^(NSDictionary *resp, NSError *err) {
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
        return @"Swipe left on a wallpaper to remove it. PosterBoard restarts after each change.";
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
    [self.client sendRequestAsync:@{ @"op": @"install", @"path": tmpPath, @"name": displayName }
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
            @"“%@” is installed — %@ descriptor%@ added to PosterBoard. It will show up in the wallpaper picker shortly.",
            name, count, count.integerValue == 1 ? @"" : @"s"];
        NSArray *warnings = [resp[@"warnings"] isKindOfClass:NSArray.class] ? resp[@"warnings"] : nil;
        if (warnings.count > 0) {
            [message appendFormat:@"\n\nNotes:\n%@", [warnings componentsJoinedByString:@"\n"]];
        }
        [self_ showAlertWithTitle:@"Installed" message:message];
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
        ? @"This deletes the wallpaper's descriptor from PosterBoard and restarts PosterBoard."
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
        if (errors.count > 0) {
            NSString *message = [NSString stringWithFormat:@"Removed %@ descriptor%@.\n\n%@",
                                 removed, removed.integerValue == 1 ? @"" : @"s", [errors componentsJoinedByString:@"\n"]];
            [self_ showAlertWithTitle:@"Removed With Issues" message:message];
        } else {
            NSString *message = [NSString stringWithFormat:@"Removed %@ descriptor%@. PosterBoard is restarting.",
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
        @"This deletes every wallpaper installed by Tendies (%lu pack%@) and restarts PosterBoard.",
        (unsigned long)count, count == 1 ? @"" : @"s"]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Remove All" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [weakSelf performResetScope:@"managed" busyText:@"Removing wallpapers…" successTitle:@"Removed"];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmResetCollections {
    if (self.busy) return;
    __weak typeof(self) weakSelf = self;
    UIAlertController *first = [UIAlertController alertControllerWithTitle:@"Reset Collections?"
                                                                   message:@"This deletes every descriptor in PosterBoard's Collections store — including stock wallpapers and anything not installed by Tendies — then restarts PosterBoard."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [first addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [first addAction:[UIAlertAction actionWithTitle:@"Continue" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        UIAlertController *second = [UIAlertController alertControllerWithTitle:@"Are You Sure?"
                                                                        message:@"This cannot be undone."
                                                                 preferredStyle:UIAlertControllerStyleAlert];
        [second addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [second addAction:[UIAlertAction actionWithTitle:@"Reset Collections" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *b) {
            [weakSelf performResetScope:@"collections" busyText:@"Resetting Collections…" successTitle:@"Collections Reset"];
        }]];
        [weakSelf presentViewController:second animated:YES completion:nil];
    }]];
    [self presentViewController:first animated:YES completion:nil];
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
        NSString *message = [NSString stringWithFormat:@"Removed %@ descriptor%@. PosterBoard is restarting.",
                             removed, removed.integerValue == 1 ? @"" : @"s"];
        [self_ showAlertWithTitle:successTitle message:message];
        [self_ reloadList];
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
        TMWallpapersViewController *self_ = weakSelf;
        if (!self_) return;
        [self_ setBusy:YES text:@"Respringing…"];
        [self_.client sendRequestAsync:@{ @"op": @"respring" } completion:^(NSDictionary *resp, NSError *err) {
            TMWallpapersViewController *s = weakSelf;
            if (!s) return;
            if (!err && resp && ![resp[@"ok"] boolValue]) {
                [s setBusy:NO text:nil];
                NSString *message = [resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Could not respring.";
                [s showAlertWithTitle:@"Respring Failed" message:message];
            }
            // On success SpringBoard is dying; wait to be killed rather than clearing the HUD.
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Alerts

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

#import "AppDelegate.h"
#import "TMWallpapersViewController.h"
#import "TMCommunityViewController.h"
#import "TMDebugViewController.h"
#import "TMTheme.h"

@implementation AppDelegate

- (void)applyGlobalAppearance {
    UIColor *accent = [TMTheme accentColor];
    self.window.tintColor = accent;

    UIUserInterfaceStyle style = UIUserInterfaceStyleUnspecified;
    self.window.overrideUserInterfaceStyle = style;

    UINavigationBarAppearance *navAppearance = [[UINavigationBarAppearance alloc] init];
    [navAppearance configureWithDefaultBackground];
    navAppearance.largeTitleTextAttributes = @{
        NSFontAttributeName: [TMTheme roundedFontOfSize:34 weight:UIFontWeightBold],
        NSForegroundColorAttributeName: UIColor.labelColor
    };
    navAppearance.titleTextAttributes = @{
        NSFontAttributeName: [TMTheme roundedFontOfSize:17 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: UIColor.labelColor
    };
    [UINavigationBar.appearance setStandardAppearance:navAppearance];
    [UINavigationBar.appearance setCompactAppearance:navAppearance];
    [UINavigationBar.appearance setScrollEdgeAppearance:navAppearance];

    UITabBarAppearance *tabAppearance = [[UITabBarAppearance alloc] init];
    [tabAppearance configureWithDefaultBackground];
    UITabBarItemAppearance *itemAppearance = tabAppearance.stackedLayoutAppearance;
    itemAppearance.selected.iconColor = accent;
    itemAppearance.selected.titleTextAttributes = @{
        NSForegroundColorAttributeName: accent,
        NSFontAttributeName: [TMTheme roundedFontOfSize:10 weight:UIFontWeightSemibold]
    };
    itemAppearance.normal.iconColor = UIColor.secondaryLabelColor;
    itemAppearance.normal.titleTextAttributes = @{
        NSForegroundColorAttributeName: UIColor.secondaryLabelColor,
        NSFontAttributeName: [TMTheme roundedFontOfSize:10 weight:UIFontWeightMedium]
    };
    tabAppearance.stackedLayoutAppearance = itemAppearance;
    tabAppearance.inlineLayoutAppearance = itemAppearance;
    tabAppearance.compactInlineLayoutAppearance = itemAppearance;
    [UITabBar.appearance setStandardAppearance:tabAppearance];
    [UITabBar.appearance setScrollEdgeAppearance:tabAppearance];
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    [self applyGlobalAppearance];

    TMWallpapersViewController *installed = [[TMWallpapersViewController alloc] init];
    UINavigationController *installedNav = [[UINavigationController alloc] initWithRootViewController:installed];
    installedNav.navigationBar.prefersLargeTitles = YES;
    installedNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Installed"
                                                             image:[UIImage systemImageNamed:@"square.stack.3d.up.fill"]
                                                             tag:0];

    TMCommunityViewController *community = [[TMCommunityViewController alloc] init];
    UINavigationController *communityNav = [[UINavigationController alloc] initWithRootViewController:community];
    communityNav.navigationBar.prefersLargeTitles = YES;
    communityNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Community"
                                                             image:[UIImage systemImageNamed:@"square.grid.2x2.fill"]
                                                             tag:1];

    TMDebugViewController *debug = [[TMDebugViewController alloc] init];
    UINavigationController *debugNav = [[UINavigationController alloc] initWithRootViewController:debug];
    debugNav.navigationBar.prefersLargeTitles = YES;
    debugNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Debug"
                                                        image:[UIImage systemImageNamed:@"ladybug.fill"]
                                                        tag:2];

    UITabBarController *tabs = [[UITabBarController alloc] init];
    tabs.viewControllers = @[ installedNav, communityNav, debugNav ];
    self.window.rootViewController = tabs;
    [self.window makeKeyAndVisible];

    NSURL *launchURL = launchOptions[UIApplicationLaunchOptionsURLKey];
    if ([launchURL isKindOfClass:NSURL.class]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [installed importFileAtURL:launchURL];
        });
    }
    return YES;
}

- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    if (![url.pathExtension.lowercaseString isEqualToString:@"tendies"]) return NO;
    UITabBarController *tabs = [self.window.rootViewController isKindOfClass:UITabBarController.class]
        ? (UITabBarController *)self.window.rootViewController : nil;
    UINavigationController *installedNav = [tabs.viewControllers.firstObject isKindOfClass:UINavigationController.class]
        ? (UINavigationController *)tabs.viewControllers.firstObject : nil;
    TMWallpapersViewController *installed = [installedNav.viewControllers.firstObject isKindOfClass:TMWallpapersViewController.class]
        ? (TMWallpapersViewController *)installedNav.viewControllers.firstObject : nil;
    if (!installed) return NO;
    tabs.selectedIndex = 0;
    [installed importFileAtURL:url];
    return YES;
}

@end

#import "AppDelegate.h"
#import "TMWallpapersViewController.h"

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    TMWallpapersViewController *root = [[TMWallpapersViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    nav.navigationBar.prefersLargeTitles = YES;
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];

    NSURL *launchURL = launchOptions[UIApplicationLaunchOptionsURLKey];
    if ([launchURL isKindOfClass:NSURL.class]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [root importFileAtURL:launchURL];
        });
    }
    return YES;
}

- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    if ([url.pathExtension.lowercaseString isEqualToString:@"tendies"]) {
        TMWallpapersViewController *root = (TMWallpapersViewController *)((UINavigationController *)self.window.rootViewController).viewControllers.firstObject;
        [root importFileAtURL:url];
        return YES;
    }
    return NO;
}

@end

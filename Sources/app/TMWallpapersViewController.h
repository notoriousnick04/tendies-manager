#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface TMWallpapersViewController : UITableViewController

/// Copies the file into app storage and asks tendiesd to install it.
- (void)importFileAtURL:(NSURL *)url;

@end

NS_ASSUME_NONNULL_END

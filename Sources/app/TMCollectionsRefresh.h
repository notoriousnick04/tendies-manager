#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Pocket Poster's live Collections reload: calls IPSettingsUtilities
/// -setLanguage: with the current AppleLanguages entry so PosterBoard rebuilds
/// its Collections list without deleting any descriptors or killing PosterBoard.
FOUNDATION_EXPORT BOOL TMTriggerCollectionsRefresh(void);

NS_ASSUME_NONNULL_END

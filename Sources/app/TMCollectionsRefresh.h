#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Pocket Poster's live Collections reload: calls IPSettingsUtilities
/// -setLanguage: with the current AppleLanguages entry so PosterBoard rebuilds
/// its Collections list without deleting any descriptors or killing PosterBoard.
FOUNDATION_EXPORT BOOL TMTriggerCollectionsRefresh(void);

/// Runs TMTriggerCollectionsRefresh on a serial background queue; completion
/// is delivered on the main queue. Calls are serialized so repeated installs
/// or removals cannot interleave language-change work.
FOUNDATION_EXPORT void TMTriggerCollectionsRefreshAsync(void (^ _Nullable completion)(BOOL triggered));

NS_ASSUME_NONNULL_END

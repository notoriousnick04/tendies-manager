#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// A decoded preview: either a single poster frame or an animation.
@interface TMAnimatedImage : NSObject
@property (nonatomic, strong) UIImage *poster;
@property (nonatomic, copy) NSArray<UIImage *> *frames;
@property (nonatomic, assign) NSTimeInterval duration;
- (NSUInteger)memoryCost;
@end

@protocol TMImageLoadTask <NSObject>
- (void)cancel;
@end

@interface TMImageCache : NSObject

+ (instancetype)sharedCache;

/// Loads a community preview over a fast resized proxy: a small static frame
/// arrives first (progress), then the resized preview (completion). Falls back
/// to the original URL when the proxy is unavailable. The proxy flattens
/// animated GIFs to a single frame, so this is only for grid tiles.
- (nullable id<TMImageLoadTask>)loadPreviewAtURL:(NSURL *)url
                                       progress:(nullable void (^)(TMAnimatedImage *partial))progress
                                     completion:(void (^)(TMAnimatedImage *_Nullable image))completion;

/// Loads the detail preview: the fast static proxy frame arrives first
/// (progress), then every frame of the original GIF is downloaded and decoded
/// (completion). Cached separately from the grid preview so a flattened
/// single-frame grid result never wins the lookup.
- (nullable id<TMImageLoadTask>)loadAnimatedPreviewAtURL:(NSURL *)url
                                               progress:(nullable void (^)(TMAnimatedImage *partial))progress
                                             completion:(void (^)(TMAnimatedImage *_Nullable image))completion;

@end

NS_ASSUME_NONNULL_END

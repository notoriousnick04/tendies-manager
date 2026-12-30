#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@protocol TMImageLoadTask <NSObject>
- (void)cancel;
@end

/// Loads small static poster frames for the community grid. Animated playback
/// is handled on the detail screen by a streaming CGImageSource frame player
/// that decodes frames lazily at the source GIF's native timing.
@interface TMImageCache : NSObject

+ (instancetype)sharedCache;

/// Loads a resized JPEG poster through wsrv.nl (Cloudflare-cached), falling
/// back to the original URL when the proxy fails.
- (nullable id<TMImageLoadTask>)loadPosterAtURL:(NSURL *)url
                                      completion:(void (^)(UIImage *_Nullable image))completion;

@end

NS_ASSUME_NONNULL_END

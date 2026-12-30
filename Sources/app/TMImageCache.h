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
/// arrives first (progress), then the animated preview (completion). Falls back
/// to the original URL when the proxy is unavailable.
- (nullable id<TMImageLoadTask>)loadPreviewAtURL:(NSURL *)url
                                       progress:(nullable void (^)(TMAnimatedImage *partial))progress
                                     completion:(void (^)(TMAnimatedImage *_Nullable image))completion;

@end

NS_ASSUME_NONNULL_END

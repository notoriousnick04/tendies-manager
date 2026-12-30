#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// A decoded preview: either a single poster frame or an animation.
@interface TMAnimatedImage : NSObject
@property (nonatomic, strong) UIImage *poster;
@property (nonatomic, copy) NSArray<UIImage *> *frames;
@property (nonatomic, assign) NSTimeInterval duration;
- (NSUInteger)memoryCost;
@end

@interface TMImageCache : NSObject

+ (instancetype)sharedCache;

/// Returns a cancelable task, or nil when the image is already cached.
/// Completion runs on the main queue and is skipped if the task is cancelled.
- (nullable NSURLSessionDataTask *)loadPreviewAtURL:(NSURL *)url
                                         completion:(void (^)(TMAnimatedImage *_Nullable image))completion;

@end

NS_ASSUME_NONNULL_END

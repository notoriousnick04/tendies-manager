#import "TMImageCache.h"
#import <ImageIO/ImageIO.h>

static const CGFloat kPosterMaxPixel = 360.0;

/// wsrv.nl resizes and re-encodes the preview, caching it at the edge for a
/// year. A static JPEG is ~40 KB against 0.2-5 MB for the source GIF.
static NSURL *TMProxyURL(NSURL *rawURL, NSString *options) {
    NSString *inner = rawURL.absoluteString;
    if ([inner hasPrefix:@"https://"]) inner = [inner substringFromIndex:8];
    else if ([inner hasPrefix:@"http://"]) inner = [inner substringFromIndex:7];
    NSString *escaped = [inner stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
    if (escaped.length == 0) return nil;
    return [NSURL URLWithString:[NSString stringWithFormat:@"https://wsrv.nl/?url=%@&%@", escaped, options]];
}

static UIImage *TMDecodePoster(NSData *data) {
    if (data.length == 0) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return nil;
    NSDictionary *opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(kPosterMaxPixel),
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES
    };
    CGImageRef thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)opts);
    UIImage *image = nil;
    if (thumb) {
        image = [UIImage imageWithCGImage:thumb];
        CGImageRelease(thumb);
    } else {
        CGImageRef frame = CGImageSourceCreateImageAtIndex(source, 0, NULL);
        if (frame) {
            image = [UIImage imageWithCGImage:frame];
            CGImageRelease(frame);
        }
    }
    CFRelease(source);
    return image;
}

@interface TMImageLoadTask : NSObject <TMImageLoadTask>
@property (atomic, assign) BOOL cancelled;
@property (nonatomic, strong, nullable) NSURLSessionDataTask *proxyTask;
@property (nonatomic, strong, nullable) NSURLSessionDataTask *fallbackTask;
@end

@implementation TMImageLoadTask
- (void)cancel {
    self.cancelled = YES;
    [self.proxyTask cancel];
    [self.fallbackTask cancel];
    self.proxyTask = nil;
    self.fallbackTask = nil;
}
@end

@interface TMImageCache ()
@property (nonatomic, strong) NSCache<NSString *, UIImage *> *memory;
@property (nonatomic, strong) NSURLSession *session;
@end

@implementation TMImageCache

+ (instancetype)sharedCache {
    static TMImageCache *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[TMImageCache alloc] init];
        cache.memory = [[NSCache alloc] init];
        cache.memory.totalCostLimit = 48 * 1024 * 1024;
        cache.memory.countLimit = 200;
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.timeoutIntervalForRequest = 20;
        config.timeoutIntervalForResource = 60;
        config.HTTPMaximumConnectionsPerHost = 8;
        cache.session = [NSURLSession sessionWithConfiguration:config];
    });
    return cache;
}

- (nullable id<TMImageLoadTask>)loadPosterAtURL:(NSURL *)url
                                      completion:(void (^)(UIImage *_Nullable))completion {
    if (!url) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return nil;
    }
    NSString *key = url.absoluteString;
    UIImage *cached = [self.memory objectForKey:key];
    if (cached) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(cached); });
        return nil;
    }

    TMImageLoadTask *loadTask = [[TMImageLoadTask alloc] init];
    __weak typeof(self) weakSelf = self;

    void (^finish)(UIImage *) = ^(UIImage *image) {
        if (loadTask.cancelled) return;
        if (image) [weakSelf.memory setObject:image forKey:key cost:(NSUInteger)(image.size.width * image.scale * image.size.height * image.scale * 4.0)];
        completion(image);
    };

    void (^startFallback)(void) = ^{
        if (loadTask.cancelled) return;
        NSURLSessionDataTask *fallback =
            [weakSelf.session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                if (error.code == NSURLErrorCancelled) return;
                BOOL ok = !error && data.length > 0 &&
                    (![response isKindOfClass:NSHTTPURLResponse.class] ||
                     ((NSHTTPURLResponse *)response).statusCode == 200);
                if (!ok) {
                    dispatch_async(dispatch_get_main_queue(), ^{ finish(nil); });
                    return;
                }
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    @autoreleasepool {
                        UIImage *image = TMDecodePoster(data);
                        dispatch_async(dispatch_get_main_queue(), ^{ finish(image); });
                    }
                });
            }];
        loadTask.fallbackTask = fallback;
        [fallback resume];
    };

    NSURL *proxy = TMProxyURL(url, @"w=360&output=jpg&q=72");
    if (!proxy) {
        startFallback();
        return loadTask;
    }

    NSURLSessionDataTask *task =
        [self.session dataTaskWithURL:proxy completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error.code == NSURLErrorCancelled) return;
            BOOL ok = !error && data.length > 0 &&
                (![response isKindOfClass:NSHTTPURLResponse.class] ||
                 ((NSHTTPURLResponse *)response).statusCode == 200);
            if (!ok) {
                dispatch_async(dispatch_get_main_queue(), ^{ startFallback(); });
                return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool {
                    UIImage *image = TMDecodePoster(data);
                    if (image) {
                        dispatch_async(dispatch_get_main_queue(), ^{ finish(image); });
                    } else {
                        dispatch_async(dispatch_get_main_queue(), ^{ startFallback(); });
                    }
                }
            });
        }];
    loadTask.proxyTask = task;
    [task resume];
    return loadTask;
}

@end

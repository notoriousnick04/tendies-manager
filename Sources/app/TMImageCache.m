#import "TMImageCache.h"
#import <ImageIO/ImageIO.h>

static const CGFloat kPreviewMaxPixel = 360.0;
static const NSUInteger kPreviewMaxFrames = 18;
static const NSUInteger kDetailMaxFrames = 24;

@implementation TMAnimatedImage

- (NSUInteger)memoryCost {
    if (self.frames.count > 0) {
        NSUInteger total = 0;
        for (UIImage *frame in self.frames) {
            total += (NSUInteger)(frame.size.width * frame.scale * frame.size.height * frame.scale * 4.0);
        }
        return total;
    }
    return (NSUInteger)(self.poster.size.width * self.poster.scale * self.poster.size.height * self.poster.scale * 4.0);
}

@end

static double TMGIFDelayAtIndex(CGImageSourceRef source, size_t index) {
    CFDictionaryRef propsRef = CGImageSourceCopyPropertiesAtIndex(source, index, NULL);
    if (!propsRef) return 0.1;
    NSDictionary *props = CFBridgingRelease(propsRef);
    NSDictionary *gif = props[(NSString *)kCGImagePropertyGIFDictionary];
    NSNumber *delay = gif[(NSString *)kCGImagePropertyGIFUnclampedDelayTime];
    if (![delay isKindOfClass:NSNumber.class] || delay.doubleValue <= 0.001) {
        delay = gif[(NSString *)kCGImagePropertyGIFDelayTime];
    }
    double value = [delay isKindOfClass:NSNumber.class] ? delay.doubleValue : 0.1;
    if (value < 0.02) value = 0.02;
    if (value > 1.0) value = 1.0;
    return value;
}

static UIImage *TMDecodeFrame(CGImageSourceRef source, size_t index, CGFloat maxPixel) {
    NSDictionary *opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(maxPixel),
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES
    };
    CGImageRef thumb = CGImageSourceCreateThumbnailAtIndex(source, index, (__bridge CFDictionaryRef)opts);
    if (!thumb) {
        CGImageRef frame = CGImageSourceCreateImageAtIndex(source, index, NULL);
        if (!frame) return nil;
        UIImage *image = [UIImage imageWithCGImage:frame];
        CGImageRelease(frame);
        return image;
    }
    UIImage *image = [UIImage imageWithCGImage:thumb];
    CGImageRelease(thumb);
    return image;
}

static TMAnimatedImage *TMDecodePreviewData(NSData *data, BOOL animate, NSUInteger maxFrames) {
    if (data.length == 0 || maxFrames == 0) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return nil;

    size_t count = animate ? CGImageSourceGetCount(source) : 1;
    TMAnimatedImage *result = [[TMAnimatedImage alloc] init];
    if (count <= 1) {
        UIImage *poster = TMDecodeFrame(source, 0, kPreviewMaxPixel);
        CFRelease(source);
        if (!poster) return nil;
        result.poster = poster;
        result.frames = @[];
        result.duration = 0;
        return result;
    }

    NSUInteger stride = count > maxFrames
        ? (NSUInteger)((count + maxFrames - 1) / maxFrames) : 1;
    NSMutableArray<UIImage *> *frames = [NSMutableArray array];
    NSTimeInterval totalDelay = 0;
    for (size_t i = 0; i < count; i += stride) {
        UIImage *frame = TMDecodeFrame(source, i, kPreviewMaxPixel);
        if (frame) {
            [frames addObject:frame];
            double delay = 0;
            size_t end = MIN(i + stride, count);
            for (size_t j = i; j < end; j++) delay += TMGIFDelayAtIndex(source, j);
            totalDelay += delay;
        }
    }
    CFRelease(source);

    if (frames.count == 0) return nil;
    result.frames = frames;
    result.poster = frames.firstObject;
    result.duration = totalDelay > 0.02 ? totalDelay : 0.1 * (NSTimeInterval)frames.count;
    return result;
}

/// wsrv.nl resizes and recompresses the preview, and caches it at the edge for
/// a year. Static JPEG frames are ~40 KB; resized GIFs a fraction of the original.
static NSURL *TMProxyURL(NSURL *rawURL, NSString *options) {
    NSString *inner = rawURL.absoluteString;
    if ([inner hasPrefix:@"https://"]) inner = [inner substringFromIndex:8];
    else if ([inner hasPrefix:@"http://"]) inner = [inner substringFromIndex:7];
    NSString *escaped = [inner stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
    if (escaped.length == 0) return nil;
    return [NSURL URLWithString:[NSString stringWithFormat:@"https://wsrv.nl/?url=%@&%@", escaped, options]];
}

@interface TMImageLoadTask : NSObject <TMImageLoadTask>
@property (atomic, assign) BOOL cancelled;
@property (nonatomic, strong, nullable) NSURLSessionDataTask *staticTask;
@property (nonatomic, strong, nullable) NSURLSessionDataTask *animTask;
@property (nonatomic, strong, nullable) NSURLSessionDataTask *fallbackTask;
@property (nonatomic, strong, nullable) TMAnimatedImage *staticImage;
@property (nonatomic, assign) BOOL finalDelivered;
@property (nonatomic, assign) BOOL fallbackStarted;
@end

@implementation TMImageLoadTask
- (void)cancel {
    self.cancelled = YES;
    [self.staticTask cancel];
    [self.animTask cancel];
    [self.fallbackTask cancel];
    self.staticTask = nil;
    self.animTask = nil;
    self.fallbackTask = nil;
}
@end

@interface TMImageCache ()
@property (nonatomic, strong) NSCache<NSString *, TMAnimatedImage *> *memory;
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
        cache.memory.countLimit = 80;
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.timeoutIntervalForRequest = 20;
        config.timeoutIntervalForResource = 60;
        config.HTTPMaximumConnectionsPerHost = 8;
        cache.session = [NSURLSession sessionWithConfiguration:config];
    });
    return cache;
}

- (void)fetchURL:(NSURL *)url
        animate:(BOOL)animate
       loadTask:(TMImageLoadTask *)loadTask
     isStaticLeg:(BOOL)isStaticLeg
     onDeliver:(void (^)(TMAnimatedImage *_Nullable image))deliver {
    NSURLSessionDataTask *task =
        [self.session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error.code == NSURLErrorCancelled) return;
            BOOL ok = !error && data.length > 0 &&
                (![response isKindOfClass:NSHTTPURLResponse.class] ||
                 ((NSHTTPURLResponse *)response).statusCode == 200);
            if (!ok) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!loadTask.cancelled) deliver(nil);
                });
                return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool {
                    TMAnimatedImage *image = TMDecodePreviewData(data, animate, animate ? kPreviewMaxFrames : 1);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (!loadTask.cancelled) deliver(image);
                    });
                }
            });
        }];
    if (isStaticLeg) loadTask.staticTask = task;
    else loadTask.animTask = task;
    [task resume];
}

- (id<TMImageLoadTask>)loadPreviewAtURL:(NSURL *)url
                               progress:(void (^)(TMAnimatedImage *_Nullable))progress
                             completion:(void (^)(TMAnimatedImage *_Nullable))completion {
    if (!url) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return nil;
    }
    NSString *key = url.absoluteString;
    TMAnimatedImage *cached = [self.memory objectForKey:key];
    if (cached) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(cached); });
        return nil;
    }

    TMImageLoadTask *loadTask = [[TMImageLoadTask alloc] init];
    BOOL isGIF = [url.pathExtension.lowercaseString isEqualToString:@"gif"];

    __weak typeof(self) weakSelf = self;
    void (^deliverFinal)(TMAnimatedImage *) = ^(TMAnimatedImage *image) {
        TMImageCache *strongSelf = weakSelf;
        if (!strongSelf || loadTask.cancelled || loadTask.finalDelivered) return;
        loadTask.finalDelivered = YES;
        if (image) {
            [strongSelf.memory setObject:image forKey:key cost:image.memoryCost];
        }
        completion(image);
    };

    void (^startRawFallback)(void) = ^{
        if (loadTask.cancelled || loadTask.fallbackStarted || loadTask.finalDelivered) return;
        loadTask.fallbackStarted = YES;
        NSURLSessionDataTask *task =
            [weakSelf.session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                if (error.code == NSURLErrorCancelled) return;
                if (error || data.length == 0) {
                    dispatch_async(dispatch_get_main_queue(), ^{ deliverFinal(nil); });
                    return;
                }
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    @autoreleasepool {
                        TMAnimatedImage *image = TMDecodePreviewData(data, isGIF, isGIF ? kPreviewMaxFrames : 1);
                        dispatch_async(dispatch_get_main_queue(), ^{ deliverFinal(image); });
                    }
                });
            }];
        loadTask.fallbackTask = task;
        [task resume];
    };

    if (!isGIF) {
        [self fetchURL:url animate:NO loadTask:loadTask isStaticLeg:NO onDeliver:^(TMAnimatedImage *image) {
            deliverFinal(image);
        }];
        return loadTask;
    }

    NSURL *staticURL = TMProxyURL(url, @"w=360&output=jpg&q=72");
    NSURL *animURL = TMProxyURL(url, @"w=360&output=gif");
    if (!staticURL || !animURL) {
        startRawFallback();
        return loadTask;
    }

    __block BOOL animFailed = NO;
    __block BOOL staticFailed = NO;
    void (^checkBothFailed)(void) = ^{
        if (animFailed && staticFailed && !loadTask.finalDelivered && !loadTask.fallbackStarted) {
            startRawFallback();
        }
    };

    [self fetchURL:staticURL animate:NO loadTask:loadTask isStaticLeg:YES onDeliver:^(TMAnimatedImage *image) {
        if (image) {
            loadTask.staticImage = image;
            if (!loadTask.finalDelivered && progress) progress(image);
        } else {
            staticFailed = YES;
            checkBothFailed();
        }
    }];
    [self fetchURL:animURL animate:YES loadTask:loadTask isStaticLeg:NO onDeliver:^(TMAnimatedImage *image) {
        if (image) {
            deliverFinal(image);
        } else {
            animFailed = YES;
            if (loadTask.staticImage) {
                deliverFinal(loadTask.staticImage);
            } else {
                checkBothFailed();
            }
        }
    }];
    return loadTask;
}

- (id<TMImageLoadTask>)loadAnimatedPreviewAtURL:(NSURL *)url
                                       progress:(void (^)(TMAnimatedImage *_Nullable))progress
                                     completion:(void (^)(TMAnimatedImage *_Nullable))completion {
    if (!url) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return nil;
    }
    // Separate key from the grid preview: the proxy returns a flattened single
    // frame, and caching that under the raw URL would hide the animation here.
    NSString *key = [url.absoluteString stringByAppendingString:@"#animated"];
    TMAnimatedImage *cached = [self.memory objectForKey:key];
    if (cached) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(cached); });
        return nil;
    }

    TMImageLoadTask *loadTask = [[TMImageLoadTask alloc] init];
    BOOL isGIF = [url.pathExtension.lowercaseString isEqualToString:@"gif"];

    __weak typeof(self) weakSelf = self;
    void (^deliverFinal)(TMAnimatedImage *) = ^(TMAnimatedImage *image) {
        TMImageCache *strongSelf = weakSelf;
        if (!strongSelf || loadTask.cancelled || loadTask.finalDelivered) return;
        loadTask.finalDelivered = YES;
        if (image) {
            [strongSelf.memory setObject:image forKey:key cost:image.memoryCost];
        }
        completion(image);
    };

    if (!isGIF) {
        [self fetchURL:url animate:NO loadTask:loadTask isStaticLeg:YES onDeliver:^(TMAnimatedImage *image) {
            deliverFinal(image);
        }];
        return loadTask;
    }

    NSURL *staticURL = TMProxyURL(url, @"w=360&output=jpg&q=72");
    if (staticURL) {
        [self fetchURL:staticURL animate:NO loadTask:loadTask isStaticLeg:YES onDeliver:^(TMAnimatedImage *image) {
            if (image) {
                loadTask.staticImage = image;
                if (!loadTask.finalDelivered && progress) progress(image);
            }
        }];
    }

    // Full GIF from the original source preserves every frame. The proxy's
    // output=gif (without n) emits only the first frame; n=-1 balloons to the
    // original 1-5 MB size and takes several seconds server-side.
    NSURLSessionDataTask *rawTask =
        [self.session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error.code == NSURLErrorCancelled) return;
            BOOL ok = !error && data.length > 0 &&
                (![response isKindOfClass:NSHTTPURLResponse.class] ||
                 ((NSHTTPURLResponse *)response).statusCode == 200);
            if (!ok) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (loadTask.cancelled) return;
                    if (loadTask.staticImage) deliverFinal(loadTask.staticImage);
                    else deliverFinal(nil);
                });
                return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool {
                    TMAnimatedImage *image = TMDecodePreviewData(data, YES, kDetailMaxFrames);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (loadTask.cancelled) return;
                        if (image.frames.count > 0) deliverFinal(image);
                        else if (loadTask.staticImage) deliverFinal(loadTask.staticImage);
                        else deliverFinal(image);
                    });
                }
            });
        }];
    loadTask.animTask = rawTask;
    [rawTask resume];
    return loadTask;
}

@end

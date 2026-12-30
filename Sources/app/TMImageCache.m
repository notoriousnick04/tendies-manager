#import "TMImageCache.h"
#import <ImageIO/ImageIO.h>

static const CGFloat kPreviewMaxPixel = 420.0;
static const NSUInteger kPreviewMaxFrames = 24;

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

static TMAnimatedImage *TMDecodePreviewData(NSData *data) {
    if (data.length == 0) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return nil;

    size_t count = CGImageSourceGetCount(source);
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

    NSUInteger stride = count > kPreviewMaxFrames
        ? (NSUInteger)((count + kPreviewMaxFrames - 1) / kPreviewMaxFrames) : 1;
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

@interface TMImageCache ()
@property (nonatomic, strong) NSCache<NSString *, TMAnimatedImage *> *memory;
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
    });
    return cache;
}

- (NSURLSessionDataTask *)loadPreviewAtURL:(NSURL *)url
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

    NSURLSessionDataTask *task =
        [NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error.code == NSURLErrorCancelled) return;
            if (error || data.length == 0) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
                return;
            }
            if ([response isKindOfClass:NSHTTPURLResponse.class] &&
                ((NSHTTPURLResponse *)response).statusCode != 200) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
                return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool {
                    TMAnimatedImage *image = TMDecodePreviewData(data);
                    if (image) {
                        [self.memory setObject:image forKey:key cost:image.memoryCost];
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{ completion(image); });
                }
            });
        }];
    [task resume];
    return task;
}

@end

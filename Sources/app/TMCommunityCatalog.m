#import "TMCommunityCatalog.h"

static NSString *const kCatalogURLString =
    @"https://raw.githubusercontent.com/CAPlayground/wallpapers/refs/heads/main/wallpapers.json";
static NSString *const kCatalogCacheName = @"tendies-community-catalog.json";
static const unsigned long long kMaxWallpaperBytes = 1024ULL * 1024ULL * 1024ULL;

static NSError *TMCatalogError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"TendiesCommunityErrorDomain"
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: message }];
}

static NSString *TMCatalogCachePath(void) {
    NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *caches = dirs.firstObject;
    if (caches.length == 0) return nil;
    return [caches stringByAppendingPathComponent:kCatalogCacheName];
}

@implementation TMCommunityWallpaper
@end

@interface TMCommunityCatalog ()
- (nullable NSArray<TMCommunityWallpaper *> *)parseData:(NSData *)data error:(NSError **)error;
@end

@interface TMCommunityDownloadDelegate : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURL *destinationURL;
@property (nonatomic, strong, nullable) NSURLSession *session;
@property (nonatomic, copy) void (^progress)(long long writtenBytes, long long expectedBytes);
@property (nonatomic, copy) void (^completion)(NSError *_Nullable error);
@property (nonatomic, strong, nullable) NSError *resultError;
@property (nonatomic, assign) BOOL moved;
@end

@implementation TMCommunityDownloadDelegate

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    void (^progress)(long long, long long) = self.progress;
    if (!progress) return;
    int64_t expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : -1;
    dispatch_async(dispatch_get_main_queue(), ^{ progress(totalBytesWritten, expected); });
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    NSURLResponse *response = downloadTask.response;
    if ([response isKindOfClass:NSHTTPURLResponse.class] &&
        ((NSHTTPURLResponse *)response).statusCode != 200) {
        self.resultError = TMCatalogError(11, [NSString stringWithFormat:@"Download returned HTTP %ld.",
                                               (long)((NSHTTPURLResponse *)response).statusCode]);
        return;
    }
    if (!location) {
        self.resultError = TMCatalogError(12, @"Download finished without a file.");
        return;
    }
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:location.path error:nil];
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    if (size == 0) {
        self.resultError = TMCatalogError(13, @"The downloaded wallpaper file is empty.");
        return;
    }
    if (size > kMaxWallpaperBytes) {
        self.resultError = TMCatalogError(14, @"The downloaded wallpaper exceeds the 1 GB limit.");
        return;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm removeItemAtURL:self.destinationURL error:nil];
    NSError *moveError = nil;
    if (![fm moveItemAtURL:location toURL:self.destinationURL error:&moveError]) {
        self.resultError = TMCatalogError(15, [@"Could not store the download: " stringByAppendingString:moveError.localizedDescription ?: @"unknown error"]);
        return;
    }
    self.moved = YES;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSError *resultError = self.resultError;
    if (!resultError && error) {
        resultError = TMCatalogError(10, [@"Download failed: " stringByAppendingString:error.localizedDescription]);
    } else if (!resultError && !self.moved) {
        resultError = TMCatalogError(12, @"Download finished without a file.");
    }
    void (^completion)(NSError *) = self.completion;
    self.completion = nil;
    self.progress = nil;
    NSURLSession *sessionToStop = self.session;
    self.session = nil;
    [sessionToStop finishTasksAndInvalidate];
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(resultError); });
    }
}

@end
@implementation TMCommunityCatalog

+ (instancetype)sharedCatalog {
    static TMCommunityCatalog *catalog = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ catalog = [[self alloc] init]; });
    return catalog;
}

static NSURL *TMResolveRelativeURL(NSString *baseString, id relative) {
    if (![relative isKindOfClass:NSString.class] || ((NSString *)relative).length == 0) return nil;
    NSString *rel = relative;
    if ([rel hasPrefix:@"/"] || [rel containsString:@".."] || [rel rangeOfString:@"://"].location != NSNotFound) {
        return nil;
    }
    NSURL *base = [NSURL URLWithString:baseString];
    if (![base.scheme isEqualToString:@"https"]) return nil;
    if (![baseString hasSuffix:@"/"]) base = [base URLByAppendingPathComponent:@""];
    NSURL *resolved = [NSURL URLWithString:rel relativeToURL:base].absoluteURL;
    if (![resolved.scheme isEqualToString:@"https"]) return nil;
    return resolved;
}

- (nullable NSArray<TMCommunityWallpaper *> *)parseData:(NSData *)data error:(NSError **)error {
    NSError *jsonError = nil;
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
    if (![root isKindOfClass:NSDictionary.class]) {
        if (error) *error = TMCatalogError(3, @"The wallpaper catalog is not valid JSON.");
        return nil;
    }
    NSString *baseString = root[@"base_url"];
    NSArray *rawItems = root[@"wallpapers"];
    if (![baseString isKindOfClass:NSString.class] || ![rawItems isKindOfClass:NSArray.class]) {
        if (error) *error = TMCatalogError(3, @"The wallpaper catalog is missing expected fields.");
        return nil;
    }

    NSMutableArray<TMCommunityWallpaper *> *items = [NSMutableArray array];
    for (id entry in rawItems) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *dict = entry;
        NSURL *fileURL = TMResolveRelativeURL(baseString, dict[@"file"]);
        NSURL *previewURL = TMResolveRelativeURL(baseString, dict[@"preview"]);
        NSString *name = [dict[@"name"] isKindOfClass:NSString.class] ? dict[@"name"] : @"Wallpaper";
        if (!fileURL) continue;
        TMCommunityWallpaper *item = [[TMCommunityWallpaper alloc] init];
        item.wallpaperID = [dict[@"id"] isKindOfClass:NSNumber.class] ? [dict[@"id"] stringValue]
            : ([dict[@"id"] isKindOfClass:NSString.class] ? dict[@"id"] : name);
        item.name = name;
        item.creator = [dict[@"creator"] isKindOfClass:NSString.class] ? dict[@"creator"] : @"unknown";
        item.summary = [dict[@"description"] isKindOfClass:NSString.class] ? dict[@"description"] : @"";
        item.source = [dict[@"from"] isKindOfClass:NSString.class] ? dict[@"from"] : @"";
        item.date = [dict[@"date"] isKindOfClass:NSNumber.class] ? [dict[@"date"] doubleValue] / 1000.0 : 0;
        item.fileURL = fileURL;
        item.previewURL = previewURL;
        [items addObject:item];
    }
    [items sortUsingComparator:^NSComparisonResult(TMCommunityWallpaper *a, TMCommunityWallpaper *b) {
        if (a.date == b.date) return [a.name localizedCaseInsensitiveCompare:b.name];
        return a.date > b.date ? NSOrderedAscending : NSOrderedDescending;
    }];
    return items;
}

- (NSArray<TMCommunityWallpaper *> *)cachedWallpapers {
    NSString *path = TMCatalogCachePath();
    if (path.length == 0) return @[];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length == 0) return @[];
    NSError *error = nil;
    NSArray<TMCommunityWallpaper *> *items = [self parseData:data error:&error];
    return items ?: @[];
}

- (void)fetchWithCompletion:(void (^)(NSArray<TMCommunityWallpaper *> *_Nullable, NSError *_Nullable))completion {
    NSURL *url = [NSURL URLWithString:kCatalogURLString];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:30];
    request.HTTPMethod = @"GET";
    NSURLSessionDataTask *task =
        [NSURLSession.sharedSession dataTaskWithRequest:request
                                      completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(nil, TMCatalogError(1, [@"Could not reach the wallpaper catalog: " stringByAppendingString:error.localizedDescription]));
                });
                return;
            }
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            if (status != 200 || data.length == 0) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(nil, TMCatalogError(2, [NSString stringWithFormat:@"The wallpaper catalog returned HTTP %ld.", (long)status]));
                });
                return;
            }
            NSError *parseError = nil;
            NSArray<TMCommunityWallpaper *> *items = [self parseData:data error:&parseError];
            if (!items) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, parseError); });
                return;
            }
            NSString *cachePath = TMCatalogCachePath();
            if (cachePath.length > 0) {
                [data writeToFile:cachePath options:NSDataWritingAtomic error:nil];
            }
            dispatch_async(dispatch_get_main_queue(), ^{ completion(items, nil); });
        }];
    [task resume];
}


- (void)downloadWallpaper:(TMCommunityWallpaper *)wallpaper
                       to:(NSURL *)destinationURL
               completion:(void (^)(NSError *_Nullable))completion {
    [self downloadWallpaper:wallpaper to:destinationURL progress:nil completion:completion];
}

- (void)downloadWallpaper:(TMCommunityWallpaper *)wallpaper
                       to:(NSURL *)destinationURL
                 progress:(void (^ _Nullable)(long long, long long))progress
               completion:(void (^)(NSError *_Nullable))completion {
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
    config.timeoutIntervalForRequest = 30;
    config.timeoutIntervalForResource = 300;
    TMCommunityDownloadDelegate *delegate = [[TMCommunityDownloadDelegate alloc] init];
    delegate.destinationURL = destinationURL;
    delegate.progress = progress;
    delegate.completion = completion;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:delegate delegateQueue:nil];
    delegate.session = session;
    NSURLSessionDownloadTask *task = [session downloadTaskWithURL:wallpaper.fileURL];
    [task resume];
}
@end

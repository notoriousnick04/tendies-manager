#import "TMCommunityCatalog.h"

static const unsigned long long kMaxWallpaperBytes = 1024ULL * 1024ULL * 1024ULL;

static NSError *TMCatalogError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"TendiesCommunityErrorDomain"
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: message }];
}

static NSString *TMCatalogCacheDir(void) {
    NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    return dirs.firstObject;
}

static NSString *TMCatalogCachePath(NSString *key) {
    NSString *caches = TMCatalogCacheDir();
    if (caches.length == 0) return nil;
    return [caches stringByAppendingPathComponent:
            [NSString stringWithFormat:@"tendies-community-catalog-%@.json", key]];
}

static NSString *TMLegacyCatalogCachePath(void) {
    NSString *caches = TMCatalogCacheDir();
    if (caches.length == 0) return nil;
    return [caches stringByAppendingPathComponent:@"tendies-community-catalog.json"];
}

static NSURL *TMResolveRelativeURL(NSString *baseString, id relative) {
    if (![relative isKindOfClass:NSString.class] || ((NSString *)relative).length == 0) return nil;
    NSString *rel = relative;
    if ([rel hasPrefix:@"/"] || [rel containsString:@".."] || [rel rangeOfString:@"://"].location != NSNotFound) {
        return nil;
    }
    NSString *encoded = [rel stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    if (encoded.length == 0) return nil;
    NSURL *base = [NSURL URLWithString:baseString];
    if (![base.scheme isEqualToString:@"https"]) return nil;
    if (![baseString hasSuffix:@"/"]) base = [base URLByAppendingPathComponent:@""];
    NSURL *resolved = [NSURL URLWithString:encoded relativeToURL:base].absoluteURL;
    if (![resolved.scheme isEqualToString:@"https"]) return nil;
    return resolved;
}

@implementation TMCommunityWallpaper
@end

/// One registered remote catalog. The parser is chosen by kind so adding a
/// third source means one entry in TMCatalogSources() plus one parser case.
typedef NS_ENUM(NSInteger, TMCatalogSourceKind) {
    TMCatalogSourceCAPlayground = 0,
    TMCatalogSourceNuggetCustom = 1,
};

@interface TMCatalogSource : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *manifestURL;
@property (nonatomic, copy) NSString *baseURL;
@property (nonatomic, assign) TMCatalogSourceKind kind;
@end

@implementation TMCatalogSource
@end

static NSArray<TMCatalogSource *> *TMCatalogSources(void) {
    static NSArray<TMCatalogSource *> *sources = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        TMCatalogSource *ca = [[TMCatalogSource alloc] init];
        ca.key = @"caplayground";
        ca.name = @"CAPlayground";
        ca.manifestURL = @"https://raw.githubusercontent.com/CAPlayground/wallpapers/refs/heads/main/wallpapers.json";
        ca.baseURL = @"https://raw.githubusercontent.com/CAPlayground/wallpapers/refs/heads/main/";
        ca.kind = TMCatalogSourceCAPlayground;

        TMCatalogSource *nugget = [[TMCatalogSource alloc] init];
        nugget.key = @"nugget-custom";
        nugget.name = @"Nugget";
        nugget.manifestURL = @"https://raw.githubusercontent.com/SerStars/Nugget-Wallpapers/main/wallpapers-custom.json";
        nugget.baseURL = @"https://raw.githubusercontent.com/SerStars/Nugget-Wallpapers/main/";
        nugget.kind = TMCatalogSourceNuggetCustom;
        sources = @[ ca, nugget ];
    });
    return sources;
}

static BOOL TMCatalogEntryIsExcluded(NSDictionary *dict, TMCatalogSourceKind kind) {
    if (kind == TMCatalogSourceNuggetCustom) {
        NSString *url = [dict[@"url"] isKindOfClass:NSString.class] ? dict[@"url"] : @"";
        NSString *preview = [dict[@"preview"] isKindOfClass:NSString.class] ? dict[@"preview"] : @"";
        NSString *joined = [[url stringByAppendingString:@"\n"] stringByAppendingString:preview].lowercaseString;
        // Only the custom manifest is registered; passcode themes and Apple
        // templates live in separate manifests and never enter the grid.
        if ([joined containsString:@"passtheme"] || [joined containsString:@"passcode"] ||
            [joined containsString:@"wallpapers-apple"] || [joined containsString:@"/apple/"]) {
            return YES;
        }
    }
    return NO;
}

@interface TMCommunityCatalog ()
- (nullable NSArray<TMCommunityWallpaper *> *)parseData:(NSData *)data
                                                 source:(TMCatalogSource *)source
                                                  error:(NSError **)error;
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

- (NSArray<NSDictionary<NSString *, NSString *> *> *)sources {
    NSMutableArray *out = [NSMutableArray array];
    for (TMCatalogSource *source in TMCatalogSources()) {
        [out addObject:@{ @"key": source.key, @"name": source.name }];
    }
    return out;
}

- (nullable NSArray<TMCommunityWallpaper *> *)parseCAPlaygroundData:(NSData *)data error:(NSError **)error {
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
    TMCatalogSource *source = TMCatalogSources().firstObject;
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
        item.sourceKey = source.key;
        item.sourceName = source.name;
        item.date = [dict[@"date"] isKindOfClass:NSNumber.class] ? [dict[@"date"] doubleValue] / 1000.0 : 0;
        item.fileURL = fileURL;
        item.previewURL = previewURL;
        [items addObject:item];
    }
    return items;
}

- (nullable NSArray<TMCommunityWallpaper *> *)parseNuggetCustomData:(NSData *)data source:(TMCatalogSource *)source error:(NSError **)error {
    NSError *jsonError = nil;
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
    NSArray *rawItems = nil;
    NSString *baseString = source.baseURL;
    if ([root isKindOfClass:NSArray.class]) {
        rawItems = root;
    } else if ([root isKindOfClass:NSDictionary.class]) {
        rawItems = [root[@"wallpapers"] isKindOfClass:NSArray.class] ? root[@"wallpapers"] : nil;
        if ([root[@"base_url"] isKindOfClass:NSString.class]) baseString = root[@"base_url"];
    }
    if (![rawItems isKindOfClass:NSArray.class]) {
        if (error) *error = TMCatalogError(3, @"The Nugget catalog is not valid JSON.");
        return nil;
    }
    NSMutableArray<TMCommunityWallpaper *> *items = [NSMutableArray array];
    for (id entry in rawItems) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *dict = entry;
        if (TMCatalogEntryIsExcluded(dict, source.kind)) continue;
        NSURL *fileURL = TMResolveRelativeURL(baseString, dict[@"url"]);
        NSURL *previewURL = TMResolveRelativeURL(baseString, dict[@"preview"]);
        NSString *name = [dict[@"name"] isKindOfClass:NSString.class] ? dict[@"name"] : @"Wallpaper";
        if (!fileURL) continue;
        id ident = dict[@"id"];
        NSString *identString = nil;
        if ([ident isKindOfClass:NSNumber.class]) identString = [ident stringValue];
        else if ([ident isKindOfClass:NSString.class]) identString = ident;
        if (identString.length == 0) identString = name;
        id authors = dict[@"authors"];
        NSString *creator = @"unknown";
        if ([authors isKindOfClass:NSString.class] && ((NSString *)authors).length) {
            creator = authors;
        } else if ([authors isKindOfClass:NSArray.class]) {
            NSMutableArray<NSString *> *parts = [NSMutableArray array];
            for (id a in (NSArray *)authors) {
                if ([a isKindOfClass:NSString.class] && ((NSString *)a).length) [parts addObject:a];
            }
            if (parts.count) creator = [parts componentsJoinedByString:@", "];
        }
        TMCommunityWallpaper *item = [[TMCommunityWallpaper alloc] init];
        item.wallpaperID = [NSString stringWithFormat:@"%@:%@", source.key, identString];
        item.name = name;
        item.creator = creator;
        item.summary = [dict[@"description"] isKindOfClass:NSString.class] ? dict[@"description"] : @"";
        if ([dict[@"contest"] isKindOfClass:NSString.class] && ((NSString *)dict[@"contest"]).length) {
            item.summary = item.summary.length
                ? [NSString stringWithFormat:@"%@\n%@", item.summary, dict[@"contest"]]
                : dict[@"contest"];
        }
        item.source = @"nugget";
        item.sourceKey = source.key;
        item.sourceName = source.name;
        item.date = 0;
        item.fileURL = fileURL;
        item.previewURL = previewURL;
        [items addObject:item];
    }
    return items;
}

- (nullable NSArray<TMCommunityWallpaper *> *)parseData:(NSData *)data
                                                 source:(TMCatalogSource *)source
                                                  error:(NSError **)error {
    NSArray<TMCommunityWallpaper *> *items = nil;
    switch (source.kind) {
        case TMCatalogSourceCAPlayground:
            items = [self parseCAPlaygroundData:data error:error];
            break;
        case TMCatalogSourceNuggetCustom:
            items = [self parseNuggetCustomData:data source:source error:error];
            break;
    }
    if (!items) return nil;
    return [items sortedArrayUsingComparator:^NSComparisonResult(TMCommunityWallpaper *a, TMCommunityWallpaper *b) {
        if (a.date == b.date) return [a.name localizedCaseInsensitiveCompare:b.name];
        return a.date > b.date ? NSOrderedAscending : NSOrderedDescending;
    }];
}

- (NSArray<TMCommunityWallpaper *> *)cachedWallpapers {
    NSMutableArray<TMCommunityWallpaper *> *all = [NSMutableArray array];
    for (TMCatalogSource *source in TMCatalogSources()) {
        NSString *path = TMCatalogCachePath(source.key);
        NSData *data = path.length ? [NSData dataWithContentsOfFile:path] : nil;
        if (data.length == 0 && source.kind == TMCatalogSourceCAPlayground) {
            NSString *legacy = TMLegacyCatalogCachePath();
            data = legacy.length ? [NSData dataWithContentsOfFile:legacy] : nil;
        }
        if (data.length == 0) continue;
        NSError *error = nil;
        NSArray<TMCommunityWallpaper *> *items = [self parseData:data source:source error:&error];
        if (items.count) [all addObjectsFromArray:items];
    }
    [all sortUsingComparator:^NSComparisonResult(TMCommunityWallpaper *a, TMCommunityWallpaper *b) {
        if (a.date == b.date) return [a.name localizedCaseInsensitiveCompare:b.name];
        return a.date > b.date ? NSOrderedAscending : NSOrderedDescending;
    }];
    return all;
}

- (void)fetchWithCompletion:(void (^)(NSArray<TMCommunityWallpaper *> *_Nullable, NSError *_Nullable))completion {
    NSArray<TMCatalogSource *> *sources = TMCatalogSources();
    NSMutableArray<TMCommunityWallpaper *> *items = [NSMutableArray array];
    NSMutableArray<NSString *> *errors = [NSMutableArray array];
    NSLock *lock = [[NSLock alloc] init];
    dispatch_group_t group = dispatch_group_create();
    NSUInteger total = sources.count;
    if (total == 0) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(@[], nil); });
        return;
    }

    for (TMCatalogSource *source in sources) {
        NSURL *url = [NSURL URLWithString:source.manifestURL];
        if (!url) {
            [lock lock];
            [errors addObject:[NSString stringWithFormat:@"%@: invalid catalog URL", source.name]];
            [lock unlock];
            continue;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                               cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                           timeoutInterval:30];
        request.HTTPMethod = @"GET";
        dispatch_group_enter(group);
        NSURLSessionDataTask *task =
            [NSURLSession.sharedSession dataTaskWithRequest:request
                                          completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
                NSString *message = nil;
                NSArray<TMCommunityWallpaper *> *parsed = nil;
                if (error) {
                    message = [NSString stringWithFormat:@"%@: %@", source.name, error.localizedDescription];
                } else if (status != 200 || data.length == 0) {
                    message = [NSString stringWithFormat:@"%@ returned HTTP %ld.", source.name, (long)status];
                } else {
                    NSError *parseError = nil;
                    parsed = [self parseData:data source:source error:&parseError];
                    if (!parsed) {
                        message = [NSString stringWithFormat:@"%@: %@", source.name,
                                   parseError.localizedDescription ?: @"invalid catalog"];
                    } else {
                        NSString *cachePath = TMCatalogCachePath(source.key);
                        if (cachePath.length > 0) {
                            [data writeToFile:cachePath options:NSDataWritingAtomic error:nil];
                        }
                    }
                }
                [lock lock];
                if (parsed) [items addObjectsFromArray:parsed];
                if (message) [errors addObject:message];
                [lock unlock];
                dispatch_group_leave(group);
            }];
        [task resume];
    }

    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        [lock lock];
        NSArray<TMCommunityWallpaper *> *snapshot = [items copy];
        NSArray<NSString *> *errorList = [errors copy];
        [lock unlock];
        if (snapshot.count > 0 || errorList.count == 0) {
            if (errorList.count) NSLog(@"[TendiesManager] community catalog partial failure: %@", [errorList componentsJoinedByString:@"; "]);
            completion(snapshot, nil);
        } else {
            NSString *message = [@"Could not reach the wallpaper catalog: " stringByAppendingString:
                                 [errorList componentsJoinedByString:@" | "]];
            completion(nil, TMCatalogError(1, message));
        }
    });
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
